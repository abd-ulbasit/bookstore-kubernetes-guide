#!/usr/bin/env bash
# Lab 15.09, break-glass inside Kubernetes. Tier A (kind). Steps 8a to 8k.
#
# Run this ONLY against a kind cluster you own. It builds its own cluster,
# p15-09-audit, because the API server must write an audit log and a cluster
# made earlier cannot be changed to do that. It never touches your current
# kubeconfig: the cluster's credentials go to a temporary kubeconfig, and the
# script refuses to run unless that kubeconfig's context is kind-p15-09-audit.
# It needs docker, kind, kubectl, jq and openssl, and GNU date. It downloads
# no tool, so there is nothing to pin or checksum beyond the node and
# workload images, which are pinned by digest. Nothing here reaches a cloud.
#
# What it shows, in the order of the transcript's step numbers (the chapter's
# own steps are 0 to 8, so these are 8a to 8k):
#   8a  the audit-enabled cluster, the namespace p15-09-app (restricted) and
#       one workload with the baseline
#   8b  the anti-pattern: a query that lists every standing binding to
#       cluster-admin
#   8c  the break-glass identity at rest: a ServiceAccount and a narrow Role,
#       with no binding, so no authority
#   8d  the grant: a RoleBinding that carries an expiry, a ServiceAccount token
#       with a ten-minute life (kubectl create token --duration), used to make
#       the emergency fix, and refused anything beyond the Role
#   8e  the second form: a client certificate from a CertificateSigningRequest
#       with spec.expirationSeconds, bound through a group
#   8f  where the use shows up: the API server audit log
#   8g  removing one binding while its credential is still alive
#   8h  the proof that a credential stops working after expiry, with its
#       binding still in place. A certificate fails at its NotAfter; a token
#       is accepted for up to one minute past its exp, so the script probes
#       the token twice
#   8i  what the audit log holds for the denied and expired requests
#   8j  the sweep that removes expired bindings, and the cluster-admin query
#       again
#   8k  teardown
#
# It creates one namespace, p15-09-app, labelled restricted for enforce, audit
# and warn, and one CertificateSigningRequest, p15-09-alice. The cleanup
# deletes the namespace, the request and the whole kind cluster. It refuses to
# start if the cluster or the namespace already exists.
#
# Three steps are labelled deliberate: a token lifetime under ten minutes that
# the API server refuses, the break-glass identity trying to bind itself
# cluster-admin, and the credentials used after they expired. Nothing here is
# insecure on purpose.
#
# The two credentials are issued together, with the shortest lifetime the API
# allows (ten minutes), and the script waits for both to pass their expiry, so
# the run takes about 15 minutes.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
POLICY_SRC="$REPO/full-guide/examples/security-lab/audit/audit-policy.yaml"
[ -f "$POLICY_SRC" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

# ---- pins -------------------------------------------------------------------
NODE_IMAGE="kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5"
BUSYBOX="docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662"

CLUSTER=p15-09-audit
NS=p15-09-app
CERT_USER=p15-09-alice
CERT_GROUP=p15-09-breakglass
SA_USER="system:serviceaccount:$NS:breakglass"
AUDIT_NODE="$CLUSTER-control-plane"
EXPIRES_KEY=breakglass.example.invalid/expires

WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/p1509.XXXXXX")
export KUBECONFIG="$WORK/admin.kubeconfig"
SA_KC="$WORK/breakglass-sa.kubeconfig"
CERT_KC="$WORK/breakglass-cert.kubeconfig"
export NS CERT_USER CERT_GROUP SA_USER CLUSTER WORK SA_KC CERT_KC AUDIT_NODE EXPIRES_KEY BUSYBOX
pass=0; fail=0; have_cluster=0

check() { # check LABEL CMD...: record one pass or one failure
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then echo "check ok: $label"; pass=$((pass + 1)); else echo "check FAILED: $label"; fail=$((fail + 1)); fi
}

cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kind delete cluster --name "$CLUSTER" >/dev/null 2>&1
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

command -v kind >/dev/null && command -v kubectl >/dev/null && command -v jq >/dev/null && command -v openssl >/dev/null && command -v docker >/dev/null || { echo "needs docker, kind, kubectl, jq and openssl" >&2; exit 2; }
date -d @0 >/dev/null 2>&1 || { echo "needs GNU date (on macOS, install coreutils and put gdate first)" >&2; exit 2; }
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "a kind cluster named $CLUSTER already exists; delete it first" >&2; exit 2
fi

# ---- 8a ---------------------------------------------------------------------
echo '## step 8a: a kind cluster whose API server writes an audit log, and one workload'
mkdir -p "$WORK/audit"
cp "$POLICY_SRC" "$WORK/audit/audit-policy.yaml"
cat > "$WORK/cluster.yaml" <<YAML
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: $CLUSTER
nodes:
  - role: control-plane
    image: $NODE_IMAGE
    extraMounts:
      - hostPath: $WORK/audit/audit-policy.yaml
        containerPath: /etc/kubernetes/policies/audit-policy.yaml
        readOnly: true
    kubeadmConfigPatches:
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: InitConfiguration
        timeouts:
          controlPlaneComponentHealthCheck: 10m
          kubernetesAPICall: 10m
      - |
        apiVersion: kubeadm.k8s.io/v1beta4
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: audit-policy-file
              value: /etc/kubernetes/policies/audit-policy.yaml
            - name: audit-log-path
              value: /var/log/kubernetes/kube-apiserver-audit.log
          extraVolumes:
            - name: audit-policies
              hostPath: /etc/kubernetes/policies
              mountPath: /etc/kubernetes/policies
              readOnly: true
              pathType: DirectoryOrCreate
            - name: audit-logs
              hostPath: /var/log/kubernetes
              mountPath: /var/log/kubernetes
              readOnly: false
              pathType: DirectoryOrCreate
YAML
have_cluster=1
kind create cluster --config "$WORK/cluster.yaml" --kubeconfig "$KUBECONFIG" --wait 300s >"$WORK/kind-create.log" 2>&1
ctx=$(kubectl config current-context 2>/dev/null)
if [ "$ctx" != "kind-$CLUSTER" ]; then
  echo "the context is '$ctx', not kind-$CLUSTER; refusing to go on" >&2
  tail -5 "$WORK/kind-create.log" >&2
  exit 2
fi
if kubectl get ns --no-headers 2>/dev/null | grep -q '^p15-09-'; then
  echo "a p15-09-* namespace already exists; refusing to go on" >&2; exit 2
fi
run <<'CMD'
kubectl config current-context
CMD
run <<'CMD'
docker exec "$AUDIT_NODE" grep -n 'audit-' /etc/kubernetes/manifests/kube-apiserver.yaml | head -4
CMD
kubectl wait --for=condition=Ready nodes --all --timeout=120s >/dev/null 2>&1

cat > "$WORK/app.yaml" <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: search
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: search
  namespace: $NS
spec:
  replicas: 1
  selector:
    matchLabels:
      app: search
  template:
    metadata:
      labels:
        app: search
    spec:
      serviceAccountName: search
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX # busybox:1.36
          command: ["sh", "-c", "echo search up; sleep 86400"]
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
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
YAML
run <<'CMD'
kubectl apply -f "$WORK/app.yaml"
kubectl -n "$NS" rollout status deploy/search --timeout=180s
CMD

# ---- 8b ---------------------------------------------------------------------
echo '## step 8b: the anti-pattern, a standing cluster-admin binding: find every one'
export CA_QUERY='.items[] | select(.roleRef.name == "cluster-admin") | .kind + " " + .metadata.name + " -> " + ([.subjects[]? | .kind + ":" + .name] | join(","))'
run <<'CMD'
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY"
CMD

# ---- 8c ---------------------------------------------------------------------
echo '## step 8c: the break-glass identity at rest: a ServiceAccount and a narrow Role, no binding'
cat > "$WORK/identity.yaml" <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: breakglass
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: breakglass-search
  namespace: $NS
rules:
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "patch"]
  - apiGroups: ["apps"]
    resources: ["deployments/scale"]
    verbs: ["get", "update", "patch"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch", "delete"]
  - apiGroups: [""]
    resources: ["pods/log"]
    verbs: ["get"]
YAML
run <<'CMD'
kubectl apply -f "$WORK/identity.yaml"
kubectl -n "$NS" get rolebindings,clusterrolebindings -o name | grep -c breakglass
CMD

# The kubeconfigs the engineer uses hold the cluster address and CA only until
# a credential is added. They never hold the admin client certificate.
SERVER=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$WORK/ca.crt"
for kc in "$SA_KC" "$CERT_KC"; do
  kubectl config set-cluster "$CLUSTER" --server="$SERVER" --certificate-authority="$WORK/ca.crt" --embed-certs=true --kubeconfig "$kc" >/dev/null
done

# ---- 8d ---------------------------------------------------------------------
echo '## step 8d: the grant: a RoleBinding with an expiry, a ten-minute token, the fix'
echo '## deliberate action: the API server refuses a token lifetime under ten minutes'
run <<'CMD'
kubectl -n "$NS" create token breakglass --duration=1m
CMD
EXPIRES=$(date -u -d '+10 minutes' +%Y-%m-%dT%H:%M:%SZ)
export EXPIRES
cat > "$WORK/binding-sa.yaml" <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: breakglass-sa
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: breakglass
  annotations:
    breakglass.example.invalid/incident: DRILL-001
    breakglass.example.invalid/approver: alice
    $EXPIRES_KEY: "$EXPIRES"
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: breakglass-search
subjects:
  - kind: ServiceAccount
    name: breakglass
    namespace: $NS
YAML
run <<'CMD'
kubectl apply -f "$WORK/binding-sa.yaml"
TOKEN=$(kubectl -n "$NS" create token breakglass --duration=10m)
kubectl config set-credentials breakglass --token="$TOKEN" --kubeconfig "$SA_KC" >/dev/null
kubectl config set-context breakglass --cluster="$CLUSTER" --user=breakglass --namespace="$NS" --kubeconfig "$SA_KC" >/dev/null
kubectl config use-context breakglass --kubeconfig "$SA_KC"
CMD
export TOKEN
T0=$(date +%s)
# The token is a JWT. Read its claims without printing the token.
jwt_claims() {
  local p; p=$(printf '%s' "$TOKEN" | cut -d. -f2 | tr '_-' '/+')
  while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done
  printf '%s' "$p" | base64 -d 2>/dev/null
}
export -f jwt_claims
SA_EXP=$(jwt_claims | jq -r .exp)
run <<'CMD'
jwt_claims | jq '{sub, lifetime_seconds: (.exp - .iat)}'
CMD
run <<'CMD'
kubectl --kubeconfig "$SA_KC" auth can-i --list -n "$NS" | grep -v -E 'selfsubject|clustertrustbundles|^Resources|^ *\[' | sed 's/  */ /g'
CMD
run <<'CMD'
kubectl --kubeconfig "$SA_KC" get pods
kubectl --kubeconfig "$SA_KC" scale deploy/search --replicas=2
kubectl --kubeconfig "$SA_KC" rollout restart deploy/search
kubectl --kubeconfig "$SA_KC" rollout status deploy/search --timeout=180s
kubectl --kubeconfig "$SA_KC" logs deploy/search --tail=1
CMD
echo '## what the Role does not allow (each is a deliberate attempt)'
run <<'CMD'
kubectl --kubeconfig "$SA_KC" get secrets
kubectl --kubeconfig "$SA_KC" exec deploy/search -- id
kubectl --kubeconfig "$SA_KC" -n kube-system get pods
CMD
run <<'CMD'
kubectl --kubeconfig "$SA_KC" create clusterrolebinding bg-escalate --clusterrole=cluster-admin --serviceaccount="$NS:breakglass"
CMD
check 'the token can patch deployments in the namespace' test "$(kubectl --kubeconfig "$SA_KC" auth can-i patch deployments)" = yes
check 'the token cannot read secrets' test "$(kubectl --kubeconfig "$SA_KC" auth can-i get secrets)" = no
check 'the token cannot create bindings' test "$(kubectl --kubeconfig "$SA_KC" auth can-i create rolebindings)" = no
echo

# ---- 8e ---------------------------------------------------------------------
echo '## step 8e: the second form: a client certificate from a CertificateSigningRequest, bound through a group'
run <<'CMD'
openssl genrsa -out "$WORK/$CERT_USER.key" 3072 2>/dev/null
openssl req -new -key "$WORK/$CERT_USER.key" -out "$WORK/$CERT_USER.csr" -subj "/CN=$CERT_USER/O=$CERT_GROUP"
openssl req -in "$WORK/$CERT_USER.csr" -noout -subject
CMD
CSR_B64=$(base64 < "$WORK/$CERT_USER.csr" | tr -d '\n')
jq -n --arg name "$CERT_USER" --arg req "$CSR_B64" '{
  apiVersion: "certificates.k8s.io/v1",
  kind: "CertificateSigningRequest",
  metadata: {name: $name},
  spec: {
    request: $req,
    signerName: "kubernetes.io/kube-apiserver-client",
    expirationSeconds: 600,
    usages: ["client auth"]
  }
}' > "$WORK/csr.json"
cat > "$WORK/binding-group.yaml" <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: breakglass-group
  namespace: $NS
  labels:
    app.kubernetes.io/part-of: breakglass
  annotations:
    breakglass.example.invalid/incident: DRILL-001
    breakglass.example.invalid/approver: alice
    $EXPIRES_KEY: "$EXPIRES"
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: breakglass-search
subjects:
  - kind: Group
    name: $CERT_GROUP
    apiGroup: rbac.authorization.k8s.io
YAML
run <<'CMD'
kubectl apply -f "$WORK/csr.json"
kubectl get csr "$CERT_USER" -o jsonpath='{.spec.signerName} {.spec.expirationSeconds}{"\n"}'
kubectl certificate approve "$CERT_USER"
CMD
for i in $(seq 1 30); do
  kubectl get csr "$CERT_USER" -o jsonpath='{.status.certificate}' 2>/dev/null | grep -q . && break
  sleep 1
done
kubectl get csr "$CERT_USER" -o jsonpath='{.status.certificate}' | base64 -d > "$WORK/$CERT_USER.crt"
run <<'CMD'
kubectl get csr "$CERT_USER" --no-headers | awk '{print $1, $(NF-1), $NF}'
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -subject -issuer
CMD
CERT_START=$(date -d "$(openssl x509 -in "$WORK/$CERT_USER.crt" -noout -startdate | cut -d= -f2)" +%s)
CERT_END=$(date -d "$(openssl x509 -in "$WORK/$CERT_USER.crt" -noout -enddate | cut -d= -f2)" +%s)
export CERT_START CERT_END
run <<'CMD'
echo "certificate lifetime: $((CERT_END - CERT_START)) seconds"
CMD
kubectl config set-credentials "$CERT_USER" --client-certificate="$WORK/$CERT_USER.crt" --client-key="$WORK/$CERT_USER.key" --embed-certs=true --kubeconfig "$CERT_KC" >/dev/null
kubectl config set-context breakglass --cluster="$CLUSTER" --user="$CERT_USER" --namespace="$NS" --kubeconfig "$CERT_KC" >/dev/null
kubectl config use-context breakglass --kubeconfig "$CERT_KC" >/dev/null
run <<'CMD'
kubectl --kubeconfig "$CERT_KC" get pods
CMD
run <<'CMD'
kubectl apply -f "$WORK/binding-group.yaml"
kubectl --kubeconfig "$CERT_KC" get pods
kubectl --kubeconfig "$CERT_KC" scale deploy/search --replicas=1
kubectl --kubeconfig "$CERT_KC" get secrets
CMD
check 'the certificate holder can patch deployments through the group' test "$(kubectl --kubeconfig "$CERT_KC" auth can-i patch deployments)" = yes
echo

# ---- 8f ---------------------------------------------------------------------
echo '## step 8f: where the use shows up: the API server audit log'
fetch_audit() { docker exec "$AUDIT_NODE" cat /var/log/kubernetes/kube-apiserver-audit.log > "$WORK/audit.log" 2>/dev/null; }
fetch_audit
export -f fetch_audit
EV='select(.objectRef != null) | [.verb, ((.objectRef.resource // "-") + (if .objectRef.subresource then "/" + .objectRef.subresource else "" end)), (.objectRef.name // "-"), (.responseStatus.code | tostring), (.annotations["authorization.k8s.io/decision"] // "-")] | join(" ")'
export EV
run <<'CMD'
jq -r 'select(.user.username == "system:serviceaccount:p15-09-app:breakglass" or .user.username == "p15-09-alice") | .user.username + " | " + (.user.groups | join(","))' "$WORK/audit.log" | sort -u
CMD
run <<'CMD'
jq -r "select(.user.username == \"$SA_USER\") | $EV" "$WORK/audit.log" | uniq
CMD
run <<'CMD'
jq -r "select(.user.username == \"$CERT_USER\") | $EV" "$WORK/audit.log" | uniq
CMD
run <<'CMD'
jq -r 'select(.user.username == "system:serviceaccount:p15-09-app:breakglass" and .responseStatus.code == 200 and .verb == "patch") | .annotations["authorization.k8s.io/reason"]' "$WORK/audit.log" | sort -u
CMD
run <<'CMD'
jq -r 'select(.objectRef.namespace == "p15-09-app" and .objectRef.resource == "rolebindings" and .verb == "create") | .user.username + " created " + .objectRef.name + ", expires " + .requestObject.metadata.annotations["breakglass.example.invalid/expires"]' "$WORK/audit.log" | sed -E 's/expires [0-9TZ:-]+$/expires <time>/'
CMD
run <<'CMD'
jq -r 'select(.objectRef.resource == "serviceaccounts" and .objectRef.subresource == "token" and .verb == "create" and .objectRef.name == "breakglass") | .user.username + " requested a token for " + .objectRef.name + ", code " + (.responseStatus.code | tostring) + ", has a request body: " + (.requestObject != null | tostring)' "$WORK/audit.log"
CMD
run <<'CMD'
jq -r 'select(.objectRef.name == "p15-09-alice" and .objectRef.resource == "certificatesigningrequests") | .user.username + " " + .verb + " " + .objectRef.name + (if .objectRef.subresource then "/" + .objectRef.subresource else "" end)' "$WORK/audit.log" | uniq
CMD
run <<'CMD'
echo "the token appears in the audit log $(grep -cF "$TOKEN" "$WORK/audit.log") times"
CMD
check 'the audit log names the break-glass ServiceAccount' grep -q "\"username\":\"$SA_USER\"" "$WORK/audit.log"
check 'the audit log names the certificate user' grep -q "\"username\":\"$CERT_USER\"" "$WORK/audit.log"
check 'the audit log holds no copy of the token' test "$(grep -cF "$TOKEN" "$WORK/audit.log")" = 0
echo

# ---- 8g ---------------------------------------------------------------------
echo '## step 8g: remove one binding while its credential is still alive'
run <<'CMD'
kubectl -n "$NS" delete rolebinding breakglass-group
kubectl --kubeconfig "$CERT_KC" get pods
kubectl --kubeconfig "$CERT_KC" auth can-i patch deployments
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -checkend 0
kubectl --kubeconfig "$SA_KC" get pods
CMD
check 'with its binding gone the live certificate is refused' test "$(kubectl --kubeconfig "$CERT_KC" auth can-i patch deployments)" = no
check 'the token, whose binding is intact, still works' test "$(kubectl --kubeconfig "$SA_KC" auth can-i patch deployments)" = yes
echo

# ---- 8h ---------------------------------------------------------------------
echo '## step 8h: the credentials expire with the bindings still in place'
echo "## (the script waits twice: until the certificate has expired, then until the token is a minute past its exp)"
run <<'CMD'
kubectl -n "$NS" get rolebindings -l app.kubernetes.io/part-of=breakglass -o name
CMD
UNTIL=$(( (SA_EXP > CERT_END ? SA_EXP : CERT_END) + 3 ))
now=$(date +%s); [ "$UNTIL" -gt "$now" ] && sleep $(( UNTIL - now ))
echo '## deliberate action: both credentials, used after their expiry'
run <<'CMD'
echo "the certificate expired $(( $(date +%s) - CERT_END )) seconds ago, the token's exp passed $(( $(date +%s) - SA_EXP )) seconds ago"
kubectl --kubeconfig "$CERT_KC" get pods
openssl x509 -in "$WORK/$CERT_USER.crt" -noout -checkend 0
kubectl --kubeconfig "$SA_KC" auth can-i patch deployments
CMD
check 'the expired certificate is refused although its binding existed' sh -c 'kubectl --kubeconfig "$CERT_KC" get pods 2>&1 | grep -q Unauthorized'
UNTIL=$(( SA_EXP + 75 ))
now=$(date +%s); [ "$UNTIL" -gt "$now" ] && sleep $(( UNTIL - now ))
run <<'CMD'
echo "the token's exp passed $(( $(date +%s) - SA_EXP )) seconds ago"
kubectl --kubeconfig "$SA_KC" get pods
kubectl --kubeconfig "$SA_KC" auth can-i patch deployments
kubectl -n "$NS" get rolebindings -l app.kubernetes.io/part-of=breakglass -o name
CMD
check 'the expired token is refused although its binding exists' sh -c 'kubectl --kubeconfig "$SA_KC" get pods 2>&1 | grep -q Unauthorized'
echo

# ---- 8i ---------------------------------------------------------------------
echo '## step 8i: what the audit log holds for the denied and expired requests'
fetch_audit
run <<'CMD'
jq -r 'select(.responseStatus.code == 401) | "401 " + .verb + " " + (.requestURI | split("?")[0]) + " user=" + (.user.username // "(none)") + " agent=" + (.userAgent | split(" ")[0])' "$WORK/audit.log" | sort | uniq -c
CMD
run <<'CMD'
jq -r 'select(.responseStatus.code == 403 and (.user.username == "p15-09-alice" or .user.username == "system:serviceaccount:p15-09-app:breakglass")) | .user.username + " " + .verb + " " + (.requestURI | split("?")[0]) + " " + .annotations["authorization.k8s.io/decision"]' "$WORK/audit.log" | sort | uniq -c
CMD
echo
# ---- 8j ---------------------------------------------------------------------
echo '## step 8j: the sweep removes expired bindings; then the cluster-admin query again'
export SWEEP='.items[] | select((.metadata.annotations[env.EXPIRES_KEY] // empty | fromdate) < now) | .metadata.name'
run <<'CMD'
for b in $(kubectl get rolebindings -A -l app.kubernetes.io/part-of=breakglass -o json | jq -r "$SWEEP"); do
  kubectl -n "$NS" delete rolebinding "$b"
done
CMD
run <<'CMD'
kubectl -n "$NS" get rolebindings -o name | wc -l
CMD
run <<'CMD'
kubectl delete csr "$CERT_USER"
CMD
run <<'CMD'
kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY"
CMD
check 'no break-glass binding is left' test "$(kubectl get rolebindings,clusterrolebindings -A -o name | grep -c breakglass)" = 0
check 'the cluster-admin bindings are the ones the cluster started with' test "$(kubectl get clusterrolebindings,rolebindings -A -o json | jq -r "$CA_QUERY" | grep -c bg-)" = 0
echo

# ---- 8k ---------------------------------------------------------------------
echo '## step 8k: tear down what the lab created'
run <<'CMD'
kubectl delete ns "$NS" --wait=true
CMD
run <<'CMD'
kubectl get ns --no-headers | grep -c '^p15-09-'
CMD
run <<'CMD'
kind delete cluster --name "$CLUSTER"
CMD
have_cluster=0

echo "## done: $pass checks passed, $fail failed"
if [ -n "${LAB_SUMMARY:-}" ]; then echo "15.09 break-glass: $pass checks passed, $fail failed" >> "$LAB_SUMMARY"; fi
[ "$fail" = 0 ]
