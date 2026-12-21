#!/usr/bin/env bash
# Lab 02.06, cluster-scoped policy step: ClusterNetworkPolicy above and below
# the namespace NetworkPolicy.
#
# Run this ONLY against a kind cluster you own, from the repository root or the
# guide's full-guide/ directory. Its output is appended to the chapter's
# transcript as steps 6a to 6h. It needs kubectl, curl and sha256sum, and a
# default kind cluster (kindnet as the CNI). It refuses to run when the
# ClusterNetworkPolicy CRD is already installed, because it owns the CRD and
# the agent for the length of the run and removes both at the end.
#
# What it creates:
#  - the ClusterNetworkPolicy CRD (policy.networking.k8s.io/v1alpha2, bundle
#    v0.2.1 of kubernetes-sigs/network-policy-api, experimental channel, which
#    is the channel the implementation documents), checked against a SHA-256;
#  - the kube-network-policies agent in kube-system (v1.1.3, the npa-v1alpha2
#    flavour, image pinned by digest), from the project's install-cnp.yaml at
#    the v1.1.3 commit, checked against a SHA-256. kube-system is exempt from
#    Pod Security in the guide's kind config. The agent needs it: it is a
#    privileged host-network DaemonSet with NET_ADMIN, because it programs
#    nftables and reads packets from an NFQUEUE;
#  - three namespaces, p02-06-web, p02-06-client and p02-06-other, labelled
#    restricted, with Pods that carry the guide's baseline, and the
#    NetworkPolicy and ClusterNetworkPolicy objects of each step.
# All of it is deleted at the end, including the CRD and the agent.
#
# Upstream publishes no checksum file for the CRD or the manifest. The SHA-256
# values below were computed from a download of the pinned commit, and the
# commit hash is the content address: a changed file under that hash would be
# a different commit.
#
# kind's default CNI already enforces NetworkPolicy with the same library,
# without ClusterNetworkPolicy, at NFQUEUE 101. The agent adds its own queue
# (89) and evaluates the three tiers. Two agents enforce NetworkPolicy, so a
# NetworkPolicy drop by kindnet cannot be lifted by an Admin Accept rule. The
# lab therefore shows Deny, Pass and the Baseline tier, and in step 6e an
# Accept that lifts a Baseline Deny but not a kindnet NetworkPolicy drop.
#
# Each request below waits first, silently, for up to about a minute until the
# agent has programmed the change, then issues the recorded request. The
# recorded request is a fresh call.
set +e

NS_WEB=p02-06-web
NS_CLIENT=p02-06-client
NS_OTHER=p02-06-other
CRD=clusternetworkpolicies.policy.networking.k8s.io

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kubectl get crd "$CRD" >/dev/null 2>&1; then
  echo "refusing to run: the ClusterNetworkPolicy CRD is already installed" >&2
  exit 2
fi

if [ -n "$LAB_WORK" ]; then work="$LAB_WORK"; mkdir -p "$work"; else work=$(mktemp -d); fi
export work
: > "$work/table"
cleaned=0

cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  echo '## step 6h: remove what the lab created'
  run <<'CMD'
kubectl delete clusternetworkpolicy --all --wait=true
kubectl delete namespace p02-06-web p02-06-client p02-06-other --wait=true
CMD
  run <<'CMD'
kubectl delete -f "$work/install-cnp.yaml" --wait=true
kubectl delete -f "$work/cnp-crd.yaml" --wait=true
CMD
  run <<'CMD'
kubectl get namespace -o name | grep p02-06 || echo 'no p02-06 namespaces'
kubectl get crd -o name | grep policy.networking.k8s.io || echo 'no policy.networking.k8s.io CRDs'
CMD
  echo '## done'
}
trap cleanup EXIT

# Send one request and print it as the transcript shows it. A drop shows as
# HTTP 000 and kubectl's report of curl exit code 28 (timed out).
req() {
  run <<CMD
kubectl exec -n $1 client -- curl -s -o /dev/null --max-time 3 -w 'HTTP %{http_code}\n' $2
CMD
}

# Wait until two requests in a row give the wanted result: allowed is curl exit
# 0, denied is curl exit 28 (timed out). A drop and a refusal are different.
settle() {
  local want=$1 from=$2 url=$3 rc i ok=0
  for i in $(seq 1 30); do
    kubectl exec -n "$from" client -- curl -s -o /dev/null --max-time 3 "$url" >/dev/null 2>&1
    rc=$?
    if { [ "$want" = allowed ] && [ "$rc" = 0 ]; } || { [ "$want" = denied ] && [ "$rc" = 28 ]; }; then
      ok=$((ok + 1))
      [ "$ok" -ge 2 ] && return 0
    else
      ok=0
    fi
    sleep 2
  done
  return 1
}

# expect WANT FROM_NAMESPACE URL "case" "layer that decides"
expect() {
  local out got
  settle "$1" "$2" "$3"
  out=$(req "$2" "$3")
  printf '%s\n\n' "$out"
  case "$out" in
    *"HTTP 200"*) got=allowed ;;
    *"exit code 28"*) got=denied ;;
    *) got=unexpected ;;
  esac
  [ "$got" = "$1" ] || got="$got (EXPECTED $1)"
  printf '%s|%s|%s\n' "$4" "$5" "$got" >> "$work/table"
}

echo '## step 6a: install the CRD and the agent, both pinned and checked'
run <<'CMD'
curl -fsSL -o "$work/cnp-crd.yaml" https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/2383f0113b952c1573e8f168a5caa073d26c83fc/config/crd/experimental/policy.networking.k8s.io_clusternetworkpolicies.yaml
echo "9bd0852003f65a74bfee3df20b0f102de6a4a57dc4c86c39d1e89588ae214b18  cnp-crd.yaml" | (cd "$work" && sha256sum -c -) &&
kubectl apply -f "$work/cnp-crd.yaml" &&
kubectl wait --for=condition=Established crd/clusternetworkpolicies.policy.networking.k8s.io --timeout=60s
CMD
# The apply in the block above runs only if the check before it passes (the &&
# chain). This silent gate stops the lab if the file is not the pinned one, and
# removes it: nothing was applied from it, and the exit trap runs kubectl
# delete -f on whatever file is there.
echo "9bd0852003f65a74bfee3df20b0f102de6a4a57dc4c86c39d1e89588ae214b18  cnp-crd.yaml" | (cd "$work" && sha256sum -c -) >/dev/null 2>&1 \
  || { rm -f "$work/cnp-crd.yaml"; echo "cnp-crd.yaml does not match its pinned SHA-256; stopping" >&2; exit 1; }
run <<'CMD'
kubectl get crd clusternetworkpolicies.policy.networking.k8s.io -o jsonpath='bundle {.metadata.annotations.policy\.networking\.k8s\.io/bundle-version}, channel {.metadata.annotations.policy\.networking\.k8s\.io/channel}{"\n"}{range .spec.versions[*]}{.name} served={.served} storage={.storage}{"\n"}{end}'
CMD
run <<'CMD'
curl -fsSL -o "$work/install-cnp.yaml" https://raw.githubusercontent.com/kubernetes-sigs/kube-network-policies/d3fc697c1acaa0c8872c262ff3e04d8299eac6b3/install-cnp.yaml
echo "2ea55cc84fd7580d71431333056eb6e756ab82b4a69816b15570893cdc54f46e  install-cnp.yaml" | (cd "$work" && sha256sum -c -) &&
sed -i 's#image: registry.k8s.io/networking/kube-network-policies:v1.1.2-npa-v1alpha2#image: registry.k8s.io/networking/kube-network-policies@sha256:42bd8ca4525be013fcb75b6c0e4db57995ffa043595604d930dd5f4f1b44c604#' "$work/install-cnp.yaml" &&
grep 'image:' "$work/install-cnp.yaml" &&
kubectl apply -f "$work/install-cnp.yaml" &&
kubectl -n kube-system rollout status daemonset/kube-network-policies --timeout=180s
CMD
# The rewrite and the apply in the block above run only if the check before
# them passes (the && chain). This silent gate checks the file again: the block
# rewrote the image line after the check, so undo that one substitution before
# hashing. On a mismatch it removes the file, so the exit trap does not run
# kubectl delete -f on it.
[ "$(sed 's#image: registry.k8s.io/networking/kube-network-policies@sha256:42bd8ca4525be013fcb75b6c0e4db57995ffa043595604d930dd5f4f1b44c604#image: registry.k8s.io/networking/kube-network-policies:v1.1.2-npa-v1alpha2#' "$work/install-cnp.yaml" | sha256sum | cut -d' ' -f1)" = 2ea55cc84fd7580d71431333056eb6e756ab82b4a69816b15570893cdc54f46e ] \
  || { rm -f "$work/install-cnp.yaml"; echo "install-cnp.yaml does not match its pinned SHA-256; stopping" >&2; exit 1; }
run <<'CMD'
kubectl -n kube-system get daemonset kindnet kube-network-policies
kubectl get clusternetworkpolicy
CMD

echo '## step 6b: an Admin Deny that a NetworkPolicy allow cannot lift'
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-web
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-client
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: Namespace
metadata:
  name: p02-06-other
  labels:
    lab: p02-06-admin
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: web-sa, namespace: p02-06-web }
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: client-sa, namespace: p02-06-client }
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: { name: client-sa, namespace: p02-06-other }
automountServiceAccountToken: false
---
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: p02-06-web
  labels: { app: web }
spec:
  serviceAccountName: web-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534                # nobody, a UID the image declares
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec  # busybox:1.37
      command: ["sh", "-c", "echo web > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports: [{ containerPort: 8080 }]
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
apiVersion: v1
kind: Pod
metadata:
  name: legacy
  namespace: p02-06-web
  labels: { app: legacy }
spec:
  serviceAccountName: web-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec  # busybox:1.37
      command: ["sh", "-c", "echo legacy > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
      ports: [{ containerPort: 8080 }]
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
apiVersion: v1
kind: Service
metadata: { name: web, namespace: p02-06-web }
spec:
  selector: { app: web }
  ports: [{ port: 8080, targetPort: 8080 }]
---
apiVersion: v1
kind: Service
metadata: { name: legacy, namespace: p02-06-web }
spec:
  selector: { app: legacy }
  ports: [{ port: 8080, targetPort: 8080 }]
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p02-06-client
spec:
  serviceAccountName: client-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100                  # curl_user, the UID the image declares
    runAsGroup: 101                 # curl_group
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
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
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: p02-06-other
spec:
  serviceAccountName: client-sa
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: client
      image: curlimages/curl@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4  # curlimages/curl:8.9.1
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
EOF
kubectl wait --for=condition=Ready pod/web pod/legacy -n p02-06-web --timeout=120s
kubectl wait --for=condition=Ready pod/client -n p02-06-client --timeout=120s
kubectl wait --for=condition=Ready pod/client -n p02-06-other --timeout=120s
CMD

# The namespace owner's policy: web accepts the lab namespaces on 8080.
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-lab-clients
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { lab: p02-06-admin }
      ports:
        - { protocol: TCP, port: 8080 }
EOF
CMD
WEB=http://web.p02-06-web.svc:8080/
LEGACY=http://legacy.p02-06-web.svc:8080/
expect allowed "$NS_CLIENT" "$WEB" "6b client to web: NetworkPolicy allows, no CNP" "NetworkPolicy"
expect allowed "$NS_OTHER" "$WEB" "6b other to web: NetworkPolicy allows, no CNP" "NetworkPolicy"
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: deny-client-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: deny-client-namespace
      action: Deny
      from:
        - namespaces:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
      protocols:
        - tcp:
            destinationPort: { number: 8080 }
EOF
kubectl get clusternetworkpolicy
kubectl get networkpolicy -n p02-06-web
CMD
expect denied "$NS_CLIENT" "$WEB" "6b client to web: NetworkPolicy allows, Admin Deny" "Admin tier"
expect allowed "$NS_OTHER" "$WEB" "6b other to web: NetworkPolicy allows, Deny names client" "NetworkPolicy"
run <<'CMD'
kubectl delete clusternetworkpolicy deny-client-to-web
CMD
expect allowed "$NS_CLIENT" "$WEB" "6b client to web: Admin Deny deleted" "NetworkPolicy"

echo '## step 6c: an Admin Pass that hands the decision to the namespace owner'
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: pass-client-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: delegate-client-namespace
      action: Pass
      from:
        - namespaces:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
---
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: deny-lab-to-web
spec:
  tier: Admin
  priority: 20
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: deny-every-lab-namespace
      action: Deny
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
CMD
expect allowed "$NS_CLIENT" "$WEB" "6c client to web: Pass at 10, Deny at 20, NP allows" "NetworkPolicy"
expect denied "$NS_OTHER" "$WEB" "6c other to web: Deny at 20, NP allows" "Admin tier"
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-lab-clients
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress: []
EOF
CMD
expect denied "$NS_CLIENT" "$WEB" "6c client to web: Pass at 10, NP now allows nobody" "NetworkPolicy"

echo '## step 6d: a Baseline default-deny that a NetworkPolicy can override'
run <<'CMD'
kubectl delete clusternetworkpolicy pass-client-to-web deny-lab-to-web
kubectl delete networkpolicy allow-lab-clients -n p02-06-web
CMD
# With no policy left, the request is allowed again. Wait for that, so the
# Baseline Deny below is not mistaken for a leftover drop.
settle allowed "$NS_CLIENT" "$WEB"
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: baseline-deny-lab-ingress
spec:
  tier: Baseline
  priority: 10
  subject:
    namespaces:
      matchLabels: { lab: p02-06-admin }
  ingress:
    - name: deny-lab-namespaces
      action: Deny
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
kubectl get networkpolicy -n p02-06-web
CMD
expect denied "$NS_CLIENT" "$WEB" "6d client to web: no NP, Baseline Deny" "Baseline tier"
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-client-to-web
  namespace: p02-06-web
spec:
  podSelector:
    matchLabels: { app: web }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: p02-06-client }
      ports:
        - { protocol: TCP, port: 8080 }
EOF
CMD
expect allowed "$NS_CLIENT" "$WEB" "6d client to web: NP allows, Baseline Deny" "NetworkPolicy"
expect denied "$NS_CLIENT" "$LEGACY" "6d client to legacy: no NP selects it, Baseline Deny" "Baseline tier"
expect denied "$NS_OTHER" "$WEB" "6d other to web: NP selects web, allows only client" "NetworkPolicy"

echo '## step 6e: an Admin Accept ends the evaluation, with a limit on this cluster'
run <<'CMD'
kubectl apply -f - <<'EOF'
apiVersion: policy.networking.k8s.io/v1alpha2
kind: ClusterNetworkPolicy
metadata:
  name: accept-lab-to-web
spec:
  tier: Admin
  priority: 10
  subject:
    namespaces:
      matchLabels: { kubernetes.io/metadata.name: p02-06-web }
  ingress:
    - name: accept-lab-namespaces
      action: Accept
      from:
        - namespaces:
            matchLabels: { lab: p02-06-admin }
EOF
kubectl get clusternetworkpolicy
CMD
# The legacy request goes first: it is allowed only once the agent has
# programmed the Accept, so it marks the moment to look at the second one.
expect allowed "$NS_CLIENT" "$LEGACY" "6e client to legacy: Admin Accept, Baseline Deny" "Admin tier"
expect denied "$NS_OTHER" "$WEB" "6e other to web: Admin Accept, NP drops it" "NetworkPolicy"
# Remove the namespace NetworkPolicy: the same request now follows the Accept.
run <<'CMD'
kubectl delete networkpolicy allow-client-to-web -n p02-06-web
CMD
expect allowed "$NS_OTHER" "$WEB" "6e other to web: Admin Accept, NP deleted" "Admin tier"

echo '## step 6f: the order the requests followed, one row per recorded request'
run <<'CMD'
awk -F'|' 'BEGIN { printf "%-56s %-13s %s\n", "request", "decided by", "result" } { printf "%-56s %-13s %s\n", $1, $2, $3 }' "$work/table"
CMD

echo '## step 6g: the agent logs the packets it denied, with the evaluator that decided'
run <<'CMD'
kubectl -n kube-system logs daemonset/kube-network-policies | grep 'verdict="deny"' | sed 's/.*srcPod=/srcPod=/' | awk '{ last[$NF] = $0 } END { for (e in last) print last[e] }' | sort
CMD

cleanup
exit 0
