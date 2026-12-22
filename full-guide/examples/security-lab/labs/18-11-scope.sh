#!/usr/bin/env bash
# Chapter 18.11, scoping steps 33a to 33j: a cardholder-data scope expressed in
# the cluster, and a segmentation test matrix. Tier A (kind).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must not already run Kyverno (the preflight
# refuses, exit 2, because the cleanup removes Kyverno's custom resource
# definitions). The CNI must enforce NetworkPolicy, which the default kind CNI
# does. It calls docker only to read the node container's memory at the end.
# Nothing here reaches a cloud account, and it downloads no binary: the one
# chart it needs is checked against the digest its repository index publishes
# and against a digest pinned in this file.
#
# What it shows:
#   33a  the cluster and the CNI that enforces NetworkPolicy
#   33b  scope as labels: three namespaces, one value of scope.example/pci each
#   33c  Kyverno, as 18.11 installs it (same chart, same image digests)
#   33d  a policy in Enforce that refuses a Pod whose scope label is missing or
#        does not match its namespace; three deliberate refusals
#   33e  four workloads that carry the label, and a Service for each
#   33f  deliberate: the segmentation matrix on a flat network, which fails
#   33g  default-deny plus explicit allows; the matrix passes
#   33h  deliberate: debug policies open the boundary, one side and then both;
#        the matrix catches it
#   33i  a taint on the node for in-scope workloads (one node, so a mechanism
#        check, not a separation)
#   33j  the footprint
#
# It creates four namespaces, all labelled restricted: p18-11-kyverno,
# p18-11-cde, p18-11-conn and p18-11-out. It also creates Kyverno's custom
# resource definitions and RBAC, one ClusterPolicy, and one label and one taint
# on the kind node (scope.example/pci). It deletes all of it. No workload is
# privileged, and nothing runs as root. The test traffic is plain HTTP on two
# ports between busybox Pods, with no cardholder data: the Pods serve their own
# names.
#
# Deliberate failing steps are labelled "deliberate" in their step line.
set +e

# Read commands from stdin, one per line (a line ending in a backslash joins the
# next), print each exactly as it runs, then run it.
run() {
  local line cmd
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    cmd=$line
    while [[ "$cmd" == *'\' ]]; do IFS= read -r line || break; cmd=$cmd$'\n'$line; done
    printf '$ %s\n' "$cmd"
    eval "$cmd" 2>&1 </dev/null
    echo
  done
}
note() { [ -n "$LAB_SUMMARY" ] && echo "$*" >> "$LAB_SUMMARY"; return 0; }
tick() { printf '# elapsed: %ss\n\n' "$SECONDS"; }
fail() { echo "stopping: $*" >&2; exit 2; }
BAD=0   # steps that were meant to pass and did not

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

# Preflight: the cleanup deletes Kyverno's custom resource definitions, so the
# cluster must not have any.
found=$( { kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io'
           kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno
           kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -iE 'kyverno'; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Kyverno objects, and the cleanup would delete them:" >&2
  echo "$found" >&2
  exit 2
fi

# Pinned inputs. The chart's hash is the one the repository index publishes.
KYVERNO_CHART=3.9.2;  KYVERNO_SHA=f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
BUSYBOX='docker.io/library/busybox@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5'  # busybox:1.38.0

work=$(mktemp -d) && cd "$work" || exit 1
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
# Step 33i reads a Pod that stays Pending as proof of the taint; on a cluster
# with a second node it would schedule there, so the script wants exactly one.
[ "$(kubectl get nodes -o name 2>/dev/null | wc -l | tr -d ' ')" = 1 ] || fail "the lab needs a cluster of exactly one node"
export work

# Pull a chart from its repository and check the packaged chart against the
# digest the repository index publishes and against the pinned one.
#   chart_fetch REPO_URL CHART VERSION PINNED_SHA256
chart_fetch() {
  local f="$2-$3.tgz" pub
  rm -f "$f"
  if helm pull "$2" --repo "$1" --version "$3" &&
    curl -fsSL -o "$2-index.yaml" "${1%/}/index.yaml" &&
    pub=$(awk -v n="$2" -v v="$3" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm==n {print d}' "$2-index.yaml") &&
    echo "$pub  $f" | sha256sum -c - &&
    echo "$4  $f" | sha256sum -c -; then
    return 0
  fi
  rm -f "$f"
  echo "chart_fetch: $f did not pass its digest checks; removed, not installing" >&2
  return 1
}

# One Pod that serves its own name on two ports and carries the section 1
# baseline. podyaml NAME NAMESPACE SCOPE-LABEL-OR-"" [LINES-FOR-THE-SPEC]
podyaml() {
  local name=$1 ns=$2 scope=$3 extra=$4
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
  namespace: $ns
  labels:
    app: $name
$( [ -n "$scope" ] && echo "    scope.example/pci: $scope" )
spec:
$extra
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BUSYBOX
      command: ["sh", "-c", "echo $name > /www/index.html; httpd -p 8080 -h /www; exec httpd -f -p 9090 -h /www"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: { cpu: 10m, memory: 8Mi }
        limits: { memory: 32Mi }
      volumeMounts:
        - name: www
          mountPath: /www
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: www
      emptyDir: {}
    - name: tmp
      emptyDir: {}
YAML
}

# The namespace of each workload in the matrix.
nsof() {
  case "$1" in
    pay|vault) echo p18-11-cde ;;
    gateway) echo p18-11-conn ;;
    shop) echo p18-11-out ;;
  esac
}

# One flow: a Pod asks another Pod's Service for its page, with a 3 second
# limit. wget runs inside the Pod and its own exit status comes back on a last
# line, rc=N, so a failure of kubectl exec itself has no rc line and can never
# read as a result. ALLOW when wget exits 0; DENY when wget reports its own
# "download timed out" (a dropped packet); DNS-FAIL or ERROR for anything else,
# which is not a result the matrix can use.
probe() {
  local out rc body
  out=$(kubectl exec -n "$(nsof "$1")" "$1" -c app -- sh -c 'wget -q -T 3 -O - "$0" 2>&1; echo "rc=$?"' "http://$2.$(nsof "$2").svc.cluster.local:$3/" 2>&1 </dev/null)
  rc=$(echo "$out" | sed -n 's/^rc=\([0-9][0-9]*\)$/\1/p' | tail -1)
  body=$(echo "$out" | grep -v '^rc=[0-9]*$')
  if [ -z "$rc" ]; then echo "ERROR no exit status from the Pod: $(echo "$out" | head -1)"
  elif [ "$rc" = 0 ]; then echo "ALLOW ($body)"
  elif echo "$body" | grep -q 'download timed out'; then echo DENY
  elif echo "$body" | grep -q 'bad address'; then echo DNS-FAIL
  else echo "ERROR $(echo "$body" | head -1)"; fi
}

# The matrix: every row is a flow the design allows or refuses, with the PCI DSS
# requirement it is evidence for. Sets MISMATCH to the number of rows where the
# observed answer differs from the expected one.
#   matrix FILE   (columns: from, to, port, expected, requirement; separator |)
matrix() {
  local from to port exp req res obs n=0 ok=0
  printf '%-8s %-8s %-5s %-8s %-8s %-6s %s\n' from to port expected observed result 'PCI DSS 4.0'
  while IFS='|' read -r from to port exp req; do
    [ -z "$from" ] && continue
    res=$(probe "$from" "$to" "$port")
    obs=${res%% *}
    n=$((n + 1))
    if [ "$obs" = "$exp" ]; then ok=$((ok + 1)); r=ok; else r=FAIL; fi
    printf '%-8s %-8s %-5s %-8s %-8s %-6s %s\n' "$from" "$to" "$port" "$exp" "$obs" "$r" "$req"
  done < "$1"
  MISMATCH=$((n - ok))
  echo "matrix: $n flows, $ok as expected, $MISMATCH not"
  return "$MISMATCH"
}

# Wait for the lab's custom resource definitions and namespaces to go.
wait_gone() {
  local i left nsleft
  for i in $(seq 1 60); do
    left=$(kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io')
    nsleft=$(kubectl get ns -o name | grep -c p18-11)
    [ "$left" = 0 ] && [ "$nsleft" = 0 ] && break
    sleep 3
  done
  echo "custom resource definitions left: $left"
  echo "p18-11 namespaces left: $nsleft"
  echo "node taint left: $(kubectl get node "$NODE" -o json | jq '[.spec.taints[]?|select(.key=="scope.example/pci")]|length')"
  echo "node label left: $(kubectl get node "$NODE" -o json | jq '[.metadata.labels|keys[]|select(.=="scope.example/pci")]|length')"
}

cleanup() {
  echo '## cleanup: everything this run created'
  kubectl taint node "$NODE" scope.example/pci- >/dev/null 2>&1
  kubectl label node "$NODE" scope.example/pci- >/dev/null 2>&1
  run <<'CMD'
kubectl delete clusterpolicy p18-11-scope-label --ignore-not-found --wait=false
for n in p18-11-cde p18-11-conn p18-11-out; do kubectl delete pod --all -n $n --ignore-not-found --wait=false; done
CMD
  run <<'CMD'
helm uninstall kyverno -n p18-11-kyverno --wait --timeout 3m
CMD
  kubectl delete ns p18-11-cde p18-11-conn p18-11-out p18-11-kyverno --ignore-not-found --wait=false >/dev/null 2>&1
  # The preflight found none of these before the run, so what matches now came from this run's chart.
  kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io' | xargs -r kubectl delete --wait=false >/dev/null 2>&1
  kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -iE 'kyverno' | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  echo '## cleanup: what is left'
  run <<'CMD'
wait_gone
CMD
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## step 33a: the cluster, and a network plugin that enforces NetworkPolicy'
run <<'CMD'
kubectl version
kubectl get nodes -o json | jq -r '.items[]|"\(.metadata.name) kubelet \(.status.nodeInfo.kubeletVersion), runtime \(.status.nodeInfo.containerRuntimeVersion)"'
kubectl -n kube-system get daemonset -o name
CMD

echo '## step 33b: scope as labels, one value of scope.example/pci on each namespace'
for spec in "p18-11-cde cde" "p18-11-conn connected" "p18-11-out out-of-scope"; do
  set -- $spec
  cat >> scope-ns.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $1
  labels:
    scope.example/pci: $2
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
  name: app
  namespace: $1
automountServiceAccountToken: false
---
YAML
done
cat > kyverno-ns.yaml <<'YAML'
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
YAML
run <<'CMD'
kubectl apply -f scope-ns.yaml
kubectl get ns p18-11-cde p18-11-conn p18-11-out -L scope.example/pci,pod-security.kubernetes.io/enforce
CMD

echo '## step 33c: Kyverno, as 18.11 installs it: chart checked against its published digest, images pinned by digest'
cat > kyverno-values.yaml <<'YAML'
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
YAML
run <<CMD
kubectl apply -f kyverno-ns.yaml
chart_fetch https://kyverno.github.io/kyverno/ kyverno $KYVERNO_CHART $KYVERNO_SHA
CMD
# The run block prints the checks. This silent gate stops the lab if the chart
# failed them (chart_fetch removes a tarball that did).
[ -s "kyverno-$KYVERNO_CHART.tgz" ] || fail "the Kyverno chart did not pass its digest checks"
run <<CMD
helm upgrade --install kyverno ./kyverno-$KYVERNO_CHART.tgz --namespace p18-11-kyverno -f kyverno-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
kubectl -n p18-11-kyverno get deploy
CMD

echo '## step 33d: a policy in Enforce: a Pod must carry the scope label of its namespace; three deliberate refusals'
cat > scope-policy.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p18-11-scope-label
  annotations:
    policies.kyverno.io/title: A Pod carries the scope label of its namespace
    policies.kyverno.io/category: Scope
    policies.kyverno.io/severity: high
    policies.kyverno.io/subject: Pod
    pod-policies.kyverno.io/autogen-controllers: none
    security.example/controls: "PCI-DSS-4.0:12.5.2 PCI-DSS-4.0:1.2.5 HIPAA:164.312(a)(1)"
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
YAML
podyaml nolabel p18-11-cde "" > refuse-nolabel.yaml
podyaml wrongvalue p18-11-cde out-of-scope > refuse-wrong.yaml
podyaml stray p18-11-out cde > refuse-stray.yaml
run <<'CMD'
kubectl apply -f scope-policy.yaml
kubectl wait --for=condition=Ready clusterpolicy/p18-11-scope-label --timeout=120s
kubectl get clusterpolicy p18-11-scope-label -o jsonpath='{.metadata.name}{" "}{.spec.rules[0].validate.failureAction}{"\n"}'
CMD
echo '# deliberate: no scope label in the cardholder-data namespace'
run <<'CMD'
kubectl apply -f refuse-nolabel.yaml
CMD
echo '# deliberate: the label of another scope in the cardholder-data namespace'
run <<'CMD'
kubectl apply -f refuse-wrong.yaml
CMD
echo '# deliberate: the cardholder-data label in the out-of-scope namespace'
run <<'CMD'
kubectl apply -f refuse-stray.yaml
CMD
run <<'CMD'
kubectl get pods -A -l scope.example/pci
CMD
# The three refusals must have created nothing.
[ "$(kubectl get pods -A -l scope.example/pci --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] || BAD=$((BAD + 1))

echo '## step 33e: four workloads that carry the label, admitted, each with a Service'
{
  podyaml vault p18-11-cde cde
  echo '---'
  podyaml pay p18-11-cde cde
  echo '---'
  podyaml gateway p18-11-conn connected
  echo '---'
  podyaml shop p18-11-out out-of-scope
  for w in vault pay gateway shop; do
    cat <<YAML
---
apiVersion: v1
kind: Service
metadata:
  name: $w
  namespace: $(nsof $w)
spec:
  selector:
    app: $w
  ports:
    - { name: web, port: 8080, targetPort: 8080 }
    - { name: admin, port: 9090, targetPort: 9090 }
YAML
  done
} > workloads.yaml
run <<'CMD'
kubectl apply -f workloads.yaml
kubectl wait --for=condition=Ready pod/vault pod/pay -n p18-11-cde --timeout=240s
kubectl wait --for=condition=Ready pod/gateway -n p18-11-conn --timeout=240s
kubectl wait --for=condition=Ready pod/shop -n p18-11-out --timeout=240s
kubectl get pods -A -l 'scope.example/pci' -L scope.example/pci --no-headers | awk '{print $1, $2, $3, $4, $NF}'
CMD

cat > matrix.psv <<'PSV'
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
PSV
echo '## step 33f: deliberate, the matrix on a flat network: no NetworkPolicy yet, so every refused flow is open'
run <<'CMD'
kubectl get networkpolicy -A
matrix matrix.psv
CMD
FLAT=$MISMATCH

echo '## step 33g: default-deny, DNS, and one allow for each flow the design needs; the matrix again'
for ns in p18-11-cde p18-11-conn p18-11-out; do
  cat >> netpol.yaml <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - { port: 53, protocol: UDP }
        - { port: 53, protocol: TCP }
---
YAML
done
cat >> netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: vault-from-pay
  namespace: p18-11-cde
spec:
  podSelector:
    matchLabels: { app: vault }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: { app: pay }
      ports:
        - { port: 8080, protocol: TCP }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: pay-to-vault
  namespace: p18-11-cde
spec:
  podSelector:
    matchLabels: { app: pay }
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: { app: vault }
      ports:
        - { port: 8080, protocol: TCP }
---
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
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gateway-to-pay
  namespace: p18-11-conn
spec:
  podSelector:
    matchLabels: { app: gateway }
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-11-cde
          podSelector:
            matchLabels: { app: pay }
      ports:
        - { port: 8080, protocol: TCP }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: gateway-from-shop
  namespace: p18-11-conn
spec:
  podSelector:
    matchLabels: { app: gateway }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-11-out
          podSelector:
            matchLabels: { app: shop }
      ports:
        - { port: 8080, protocol: TCP }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: shop-to-gateway
  namespace: p18-11-out
spec:
  podSelector:
    matchLabels: { app: shop }
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: p18-11-conn
          podSelector:
            matchLabels: { app: gateway }
      ports:
        - { port: 8080, protocol: TCP }
YAML
run <<'CMD'
kubectl apply -f netpol.yaml
kubectl get networkpolicy -A --no-headers | awk '{print $1, $2}'
sleep 20
matrix matrix.psv
CMD
[ "$MISMATCH" = 0 ] || BAD=$((BAD + 1))
tick

echo '## step 33h: deliberate, debug policies open the boundary: one side alone is not enough, both sides are, and the matrix notices'
cat > debug-ingress.yaml <<'YAML'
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
YAML
cat > debug-egress.yaml <<'YAML'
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
YAML
echo '# the ingress half alone: the out-of-scope namespace still refuses to send'
run <<'CMD'
kubectl apply -f debug-ingress.yaml
sleep 20
matrix matrix.psv
CMD
[ "$MISMATCH" = 0 ] || BAD=$((BAD + 1))
echo '# both halves'
run <<'CMD'
kubectl apply -f debug-egress.yaml
sleep 20
matrix matrix.psv
CMD
DRIFT=$MISMATCH
echo '# the debug policies removed again'
run <<'CMD'
kubectl delete -f debug-ingress.yaml -f debug-egress.yaml
sleep 20
matrix matrix.psv
CMD
[ "$MISMATCH" = 0 ] || BAD=$((BAD + 1))
tick

echo '## step 33i: a label and a taint on the node for in-scope workloads: the scheduler keeps other Pods off'
podyaml late-shop p18-11-out out-of-scope > late-shop.yaml
podyaml late-pay p18-11-cde cde '  nodeSelector:
    scope.example/pci: cde
  tolerations:
    - { key: scope.example/pci, operator: Equal, value: cde, effect: NoSchedule }' > late-pay.yaml
run <<'CMD'
kubectl label node "$NODE" scope.example/pci=cde
kubectl taint node "$NODE" scope.example/pci=cde:NoSchedule
kubectl apply -f late-shop.yaml -f late-pay.yaml
kubectl wait --for=condition=Ready pod/late-pay -n p18-11-cde --timeout=120s
sleep 5
kubectl get pod late-shop -n p18-11-out --no-headers | awk '{print $1, $2, $3}'
kubectl get pod late-pay -n p18-11-cde --no-headers | awk '{print $1, $2, $3}'
kubectl get events -n p18-11-out --field-selector reason=FailedScheduling -o jsonpath='{.items[0].message}{"\n"}'
kubectl get pods -A -l scope.example/pci --no-headers | wc -l
CMD
# With the taint still on: the Pod without a toleration waits, the one with it runs.
[ "$(kubectl get pod late-shop -n p18-11-out -o jsonpath='{.status.phase}' 2>/dev/null)" = Pending ] || BAD=$((BAD + 1))
[ "$(kubectl get pod late-pay -n p18-11-cde -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] || BAD=$((BAD + 1))
run <<'CMD'
kubectl taint node "$NODE" scope.example/pci=cde:NoSchedule-
kubectl wait --for=condition=Ready pod/late-shop -n p18-11-out --timeout=120s
CMD

echo '## step 33j: the footprint'
run <<'CMD'
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' $(docker ps -q --filter "name=^${NODE}$")
cat /proc/pressure/memory
echo "Pods in the lab namespaces: $(kubectl get pods -A --no-headers | grep -c '^p18-11-')"
kubectl -n p18-11-kyverno get pods --no-headers | awk '{print $1, $3}'
CMD
tick

echo '## lab complete'
[ "$FLAT" = 8 ] || BAD=$((BAD + 1))    # the chapter says 8 of 11 flows were open on a flat network
[ "$DRIFT" = 2 ] || BAD=$((BAD + 1))   # and 2 of 11 once both debug halves were applied
note "scope label policy, flat matrix ($FLAT rows open), segmented matrix, drift ($DRIFT rows open) and the node taint ran; see the transcript"
[ "$BAD" = 0 ] || { echo "lab: $BAD step(s) did not do what the chapter claims" >&2; exit 1; }
exit 0
