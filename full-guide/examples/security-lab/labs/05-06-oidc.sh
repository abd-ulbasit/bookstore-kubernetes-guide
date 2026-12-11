#!/usr/bin/env bash
# Lab 05.06, steps 6a to 6i: human login to the API server through an identity
# provider. Tier A (kind).
#
# Run this ONLY where you may create and delete a kind cluster of your own. It
# builds its own cluster, named p05-06-oidc, from a config file, because the
# API server needs a flag (--authentication-config) and a file that the
# chapter's other labs never set. It reads and writes only the kubeconfig it
# creates in its work directory, so it neither changes nor needs the current
# kubectl context of the shell, and it refuses to start if a kind cluster
# named p05-06-oidc already exists. Its output is appended to the chapter's
# transcript as steps 6a to 6i. Run it from any directory.
#
# What it shows, on one single-node cluster:
#   6a  a CA and a serving certificate for Dex, the CA flag set, so the API
#       server can trust it
#   6b  an AuthenticationConfiguration with the chapter's anonymous block and a
#       jwt authenticator (issuer, audience, a CEL claim rule, username and
#       groups mappings with a prefix), passed with --authentication-config
#   6c  Dex v2.46.1 in the namespace p05-06-dex, with one static client and
#       two static users, one group each
#   6d  an anonymous request on this cluster: refused, except the health paths
#   6e  an ID token for alice through Dex's password grant, and its claims
#   6f  kubectl auth whoami with that token
#   6g  a token Dex issued to another client, refused for its audience
#   6h  a RoleBinding to the IdP group, not to a user: one request allowed, one
#       forbidden, and bob (authenticated, other group) forbidden
#   6i  the file edited on the host while the API server runs: the CEL rule is
#       tightened and the same token is refused, with no restart
#
# It creates the namespaces p05-06-dex and p05-06-oidc-demo, both labelled
# restricted, and the Dex Deployment carries the guide's baseline. Everything
# is removed with the cluster, at the end or by the exit trap.
#
# The password grant is used only because the runner has no browser. Dex's own
# documentation calls it not recommended. The users' password is the one whose
# bcrypt hash Dex's documentation prints, and the IdP lives in memory for the
# length of this run. The interactive path (kubelogin) is described in the
# chapter and is not run here.
#
# No tool is downloaded. kind, kubectl, docker, jq, openssl and curl
# come from the machine, and the chapter's workflow installs kind v0.33.0 and
# kubectl v1.37.2. The Dex image is pinned by digest. The cluster needs
# internet access to pull it, from ghcr.io.
set +e

# Read a command from stdin, print it exactly as it runs, then run it. Nothing
# here pipes eval, so a variable a command sets stays set for the next one.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CLUSTER=p05-06-oidc
NODE=$CLUSTER-control-plane
DEX_NS=p05-06-dex
DEMO_NS=p05-06-oidc-demo
# Dex's Service gets this fixed address in the cluster's service range
# (kind's default is 10.96.0.0/16), so the issuer URL can name it before the
# cluster exists. The API server runs on the node's network and cannot resolve
# a cluster DNS name.
DEX_IP=10.96.0.250
ISSUER=https://$DEX_IP:5556/dex
CLIENT_ID=p05-06-kubectl
OTHER_ID=p05-06-other
# ghcr.io/dexidp/dex:v2.46.1, the multi-architecture index digest. The image
# declares the user dex:dex, which its Dockerfile creates as uid and gid 1001.
DEX_IMAGE='ghcr.io/dexidp/dex@sha256:65b72ca0f4b0bf6d4ada84ec21da8851782563404ac7b8f926923d27ceced9ab'
# The bcrypt hash of the string "password", as Dex's local-connector page prints it.
PASSWORD_HASH='$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W'
LAB_PASSWORD=password
ALICE_LOGIN=alice@lab.invalid
BOB_LOGIN=bob@lab.invalid
DEX_CA=auth/dex-ca.crt
TOKEN_URL=https://localhost:5556/dex/token

fails=0
note() { echo "$*" >&2; [ -n "${LAB_SUMMARY:-}" ] && echo "$*" >> "$LAB_SUMMARY"; }
# A check the transcript does not print: it records ok or FAILED on stderr and
# in the job summary, and the exit code carries the count.
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then note "ok: $what"; else note "FAILED: $what"; fails=$((fails + 1)); fi; }
diag() {
  echo "--- diagnostics (stderr only)" >&2
  kubectl -n "$DEX_NS" get pods -o wide >&2 2>&1
  kubectl -n "$DEX_NS" logs deploy/dex --tail=40 >&2 2>&1
  kubectl -n kube-system logs "kube-apiserver-$NODE" --tail=3000 2>&1 | grep -iE 'oidc|jwt|authenticat|Unable to' | tail -25 >&2
}
fail() { echo "FAILED: $*"; note "FAILED: $*"; diag; exit 1; }

for t in kind kubectl docker jq openssl curl; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on PATH" >&2; exit 2; }
done
# The cluster config uses a kubeadm v1beta4 patch, which an older kind rejects
# late, after the node image is pulled. Stop first, with a clear message.
kind version 2>/dev/null | grep -Eq '^kind v0\.33\.0( |$)' || {
  echo "needs kind v0.33.0, found: $(kind version 2>&1 | head -1)" >&2; exit 2; }
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "refusing to run: a kind cluster named $CLUSTER exists, and this lab deletes it" >&2; exit 2
fi
NODE_IMAGE=$(awk '/image: kindest\/node/ {print $2; exit}' "$here/../kind/cluster-restricted-default.yaml")
[ -n "$NODE_IMAGE" ] || { echo "no node image in cluster-restricted-default.yaml" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 2
mkdir auth pki
export KUBECONFIG="$work/kubeconfig"
OIDC_KC="$work/oidc.kubeconfig"
PF_PID=

cleanup() {
  rc=$?
  echo '## cleanup: the port-forward and the kind cluster'
  run <<'CMD'
{ kill "$PF_PID"; wait "$PF_PID"; } 2>/dev/null
kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG"
CMD
  cd / && rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT

echo '## step 6a: a CA and a serving certificate for Dex'
run <<'CMD'
kind version
kubectl version --client | head -1
jq --version
openssl version | cut -d' ' -f1,2
CMD
# The CA is written into the directory the API server will read. The server
# certificate and both private keys stay out of it.
run <<'CMD'
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -sha256 -subj "/CN=p05-06-dex-ca" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout pki/ca.key -out auth/dex-ca.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=dex" -keyout pki/dex.key -out pki/dex.csr 2>/dev/null
printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:%s,IP:127.0.0.1,DNS:localhost\n' "$DEX_IP" > pki/dex.ext
openssl x509 -req -in pki/dex.csr -CA auth/dex-ca.crt -CAkey pki/ca.key -CAcreateserial -CAserial pki/ca.srl -days 1 -sha256 -extfile pki/dex.ext -out pki/dex.crt 2>/dev/null
openssl x509 -in auth/dex-ca.crt -noout -text | grep 'CA:'
openssl x509 -in pki/dex.crt -noout -text | grep -A1 'Subject Alternative Name' | sed 's/ *$//'
openssl verify -CAfile auth/dex-ca.crt pki/dex.crt
CMD
[ -s pki/dex.crt ] || fail "the certificates were not made"

CLIENT_SECRET=$(openssl rand -hex 16)
OTHER_SECRET=$(openssl rand -hex 16)
# Dex takes any unique string as a user ID. These have the shape of a UUID.
uid() { openssl rand -hex 16 | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'; }
ALICE_ID=$(uid)
BOB_ID=$(uid)

echo '## step 6b: an AuthenticationConfiguration with a jwt authenticator, and a kind cluster that loads it'
{
  cat <<YAML
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
anonymous:
  enabled: true
  conditions:
    - path: /livez
    - path: /readyz
    - path: /healthz
jwt:
  - issuer:
      url: $ISSUER
      audiences:
        - $CLIENT_ID
      certificateAuthority: |
YAML
  sed 's/^/        /' auth/dex-ca.crt
  cat <<YAML
    claimValidationRules:
      - expression: 'claims.exp - claims.iat <= 900'
        message: the ID token lives longer than this cluster allows
    claimMappings:
      username:
        claim: preferred_username
        prefix: "oidc:"
      groups:
        claim: groups
        prefix: "oidc:"
YAML
} > auth/authentication-config.yaml
cat > kind.yaml <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
networking:
  serviceSubnet: 10.96.0.0/16
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: auth
        containerPath: /etc/kubernetes/auth
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: authentication-config
              value: /etc/kubernetes/auth/authentication-config.yaml
          extraVolumes:
            - name: oidc-auth
              hostPath: /etc/kubernetes/auth
              mountPath: /etc/kubernetes/auth
              readOnly: true
              pathType: DirectoryOrCreate
YAML
run <<'CMD'
cat auth/authentication-config.yaml
CMD
run <<'CMD'
cat kind.yaml
CMD
run <<'CMD'
kind create cluster --config kind.yaml --kubeconfig "$KUBECONFIG" --wait 180s 2>&1 | sed "s|$work|<work>|g"
CMD
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to go on: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
kubectl get nodes >/dev/null 2>&1 || fail "the cluster did not come up"
run <<'CMD'
kubectl get nodes
docker exec "$NODE" grep -n 'authentication-config' /etc/kubernetes/manifests/kube-apiserver.yaml
CMD

echo '## step 6c: Dex on the cluster, with one static client and two static users'
cat > pki/dex-config.yaml <<YAML
issuer: $ISSUER
storage:
  type: memory
web:
  https: 0.0.0.0:5556
  tlsCert: /etc/dex/tls/tls.crt
  tlsKey: /etc/dex/tls/tls.key
oauth2:
  grantTypes: ["authorization_code", "refresh_token", "password"]
  passwordConnector: local
expiry:
  idTokens: "10m"
enablePasswordDB: true
staticClients:
  - id: $CLIENT_ID
    name: kubectl
    secret: $CLIENT_SECRET
    redirectURIs:
      - http://localhost:8000
  - id: $OTHER_ID
    name: another application
    secret: $OTHER_SECRET
    redirectURIs:
      - http://localhost:8000
staticPasswords:
  - email: $ALICE_LOGIN
    hash: "$PASSWORD_HASH"
    username: alice
    preferredUsername: alice
    userID: $ALICE_ID
    groups:
      - platform-engineers
  - email: $BOB_LOGIN
    hash: "$PASSWORD_HASH"
    username: bob
    preferredUsername: bob
    userID: $BOB_ID
    groups:
      - contractors
YAML
cat > dex.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dex
  namespace: $DEX_NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: dex
  namespace: $DEX_NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: dex
  template:
    metadata:
      labels:
        app: dex
    spec:
      serviceAccountName: dex
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1001
        runAsGroup: 1001
        fsGroup: 1001
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: dex
          image: $DEX_IMAGE # ghcr.io/dexidp/dex:v2.46.1
          command: ["/usr/local/bin/dex", "serve", "/etc/dex/config/config.yaml"]
          ports:
            - name: https
              containerPort: 5556
          readinessProbe:
            tcpSocket:
              port: https
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 20m
              memory: 64Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: config
              mountPath: /etc/dex/config
              readOnly: true
            - name: tls
              mountPath: /etc/dex/tls
              readOnly: true
      volumes:
        - name: tmp
          emptyDir: {}
        - name: config
          secret:
            secretName: dex-config
        - name: tls
          secret:
            secretName: dex-tls
---
apiVersion: v1
kind: Service
metadata:
  name: dex
  namespace: $DEX_NS
spec:
  clusterIP: $DEX_IP
  selector:
    app: dex
  ports:
    - name: https
      port: 5556
      targetPort: https
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $DEX_NS
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dex-https
  namespace: $DEX_NS
spec:
  podSelector:
    matchLabels:
      app: dex
  policyTypes: [Ingress]
  ingress:
    - ports:
        - port: 5556
          protocol: TCP
YAML
run <<'CMD'
kubectl create namespace "$DEX_NS"
kubectl label namespace "$DEX_NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
kubectl -n "$DEX_NS" create secret tls dex-tls --cert pki/dex.crt --key pki/dex.key
kubectl -n "$DEX_NS" create secret generic dex-config --from-file=config.yaml=pki/dex-config.yaml
kubectl apply -f dex.yaml
CMD
run <<'CMD'
kubectl -n "$DEX_NS" rollout status deployment/dex --timeout=240s
CMD
kubectl -n "$DEX_NS" rollout status deployment/dex --timeout=5s >/dev/null 2>&1 || fail "Dex did not become ready"
# The client reaches Dex the way a laptop would, from outside the cluster.
run <<'CMD'
kubectl -n "$DEX_NS" port-forward service/dex 5556:5556 > "$work/port-forward.log" 2>&1 &
PF_PID=$!
for i in $(seq 1 30); do curl -sS --cacert "$DEX_CA" -o /dev/null https://localhost:5556/dex/.well-known/openid-configuration 2>/dev/null && break; sleep 1; done
curl -sS --cacert "$DEX_CA" https://localhost:5556/dex/.well-known/openid-configuration | jq '{issuer, token_endpoint, jwks_uri, grant_types_supported}'
CMD

echo '## step 6d: an anonymous request, on a cluster with the jwt authenticator'
# Plain HTTP requests with no credential, to the API server's own address. A
# kubeconfig that carries the cluster and no user follows, so that later the
# only credential on a request is the one the command passes.
run <<'CMD'
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > pki/apiserver-ca.crt
curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w 'anonymous, namespaces: %{http_code}\n' "$SERVER/api/v1/namespaces"
curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w 'anonymous, /livez: %{http_code}\n' "$SERVER/livez"
kubectl config view --raw --minify -o json | jq 'del(.users, .contexts[0].context.user)' > "$OIDC_KC"
CMD
check "an anonymous request for namespaces gets 401" test "$(curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w '%{http_code}' "$SERVER/api/v1/namespaces")" = 401
check "an anonymous request for /livez gets 200" test "$(curl -s --cacert pki/apiserver-ca.crt -o /dev/null -w '%{http_code}' "$SERVER/livez")" = 200

echo '## step 6e: an ID token from Dex, with the password grant, and what is in it'
run <<'CMD'
ALICE_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$CLIENT_ID:$CLIENT_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$ALICE_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
echo "ID tokens received: $(printf '%s\n' "$ALICE_TOKEN" | grep -c '^eyJ')"
CLAIMS='split(".")[1] | gsub("-";"+") | gsub("_";"/") | . as $s | ($s + "===="[0:((4 - ($s|length) % 4) % 4)]) | @base64d | fromjson | {iss, aud, preferred_username, groups, lifetime_seconds: (.exp - .iat)}'
jq -R "$CLAIMS" <<<"$ALICE_TOKEN"
CMD
case "$ALICE_TOKEN" in eyJ*) ;; *) fail "Dex returned no ID token for alice" ;; esac

echo '## step 6f: kubectl auth whoami with that token'
# The API server fetches Dex's discovery document and keys in the background,
# every 10 seconds, so the first request after a start can come before it is
# ready. Wait for it out of the transcript.
for i in $(seq 1 30); do
  kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami >/dev/null 2>&1 && break
  sleep 5
done
run <<'CMD'
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
CMD
check "whoami names the prefixed user" test "$(kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami -o jsonpath='{.status.userInfo.username}')" = oidc:alice
check "whoami lists the prefixed group" sh -c "kubectl --kubeconfig '$OIDC_KC' --token '$ALICE_TOKEN' auth whoami -o jsonpath='{.status.userInfo.groups}' | grep -q 'oidc:platform-engineers'"
[ "$(kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null)" = oidc:alice ] || fail "the API server did not accept the token"

echo '## step 6g: a token Dex issued to another client is refused'
run <<'CMD'
OTHER_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$OTHER_ID:$OTHER_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$ALICE_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
jq -R "$CLAIMS" <<<"$OTHER_TOKEN"
kubectl --kubeconfig "$OIDC_KC" --token "$OTHER_TOKEN" auth whoami
kubectl -n kube-system logs "kube-apiserver-$NODE" | grep 'Unable to authenticate' | grep -v 'not initialized' | tail -1 | sed 's/^.*Unable to authenticate the request" //'
CMD
check "a token for another audience is refused" sh -c "! kubectl --kubeconfig '$OIDC_KC' --token '$OTHER_TOKEN' auth whoami"

echo '## step 6h: bind the group, not the user: one request allowed, one forbidden'
cat > rbac.yaml <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: lab-notes
  namespace: $DEMO_NS
data:
  note: readable by the platform-engineers group
---
apiVersion: v1
kind: Secret
metadata:
  name: lab-secret
  namespace: $DEMO_NS
stringData:
  value: lab-only
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: configmap-reader
  namespace: $DEMO_NS
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: configmap-readers
  namespace: $DEMO_NS
subjects:
  - kind: Group
    name: "oidc:platform-engineers"
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: configmap-reader
  apiGroup: rbac.authorization.k8s.io
YAML
run <<'CMD'
kubectl create namespace "$DEMO_NS"
kubectl label namespace "$DEMO_NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
cat rbac.yaml
kubectl apply -f rbac.yaml
CMD
run <<'CMD'
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" -n "$DEMO_NS" get configmaps -o name
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" -n "$DEMO_NS" get secrets
CMD
run <<'CMD'
BOB_TOKEN=$(curl -sS --cacert "$DEX_CA" -u "$CLIENT_ID:$CLIENT_SECRET" -d grant_type=password --data-urlencode 'scope=openid profile groups' --data-urlencode "username=$BOB_LOGIN" --data-urlencode "password=$LAB_PASSWORD" "$TOKEN_URL" | jq -r .id_token)
kubectl --kubeconfig "$OIDC_KC" --token "$BOB_TOKEN" auth whoami
kubectl --kubeconfig "$OIDC_KC" --token "$BOB_TOKEN" -n "$DEMO_NS" get configmaps -o name
CMD
check "alice, in the bound group, lists configmaps" kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" -n "$DEMO_NS" get configmaps -o name
check "alice cannot read secrets" sh -c "! kubectl --kubeconfig '$OIDC_KC' --token '$ALICE_TOKEN' -n '$DEMO_NS' get secrets"
check "bob is authenticated" kubectl --kubeconfig "$OIDC_KC" --token "$BOB_TOKEN" auth whoami
check "bob, in another group, cannot list configmaps" sh -c "! kubectl --kubeconfig '$OIDC_KC' --token '$BOB_TOKEN' -n '$DEMO_NS' get configmaps -o name"

echo '## step 6i: edit the file while the API server runs: the same token is refused'
run <<'CMD'
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
sed 's/<= 900/<= 300/' auth/authentication-config.yaml > auth/authentication-config.yaml.new
mv auth/authentication-config.yaml.new auth/authentication-config.yaml
grep 'claims.exp' auth/authentication-config.yaml
for i in $(seq 1 60); do kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami >/dev/null 2>&1 || break; sleep 5; done
kubectl --kubeconfig "$OIDC_KC" --token "$ALICE_TOKEN" auth whoami
kubectl -n kube-system logs "kube-apiserver-$NODE" | grep 'Unable to authenticate' | grep -v 'not initialized' | tail -1 | sed 's/^.*Unable to authenticate the request" //'
CMD
check "after the edit the same token is refused" sh -c "! kubectl --kubeconfig '$OIDC_KC' --token '$ALICE_TOKEN' auth whoami"

[ "$fails" -eq 0 ] || diag
echo '## lab complete'
if [ "$fails" -eq 0 ]; then exit 0; else exit 1; fi
