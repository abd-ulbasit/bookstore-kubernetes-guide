#!/usr/bin/env bash
# Lab 11.04, SVID step: capture one real workload SVID from Istio ambient mode.
#
# It installs Istio ambient at a pinned release with istioctl (the binary is
# checked against the SHA-256 Istio publishes), enrolls one test namespace,
# runs two baseline workloads that use distinct ServiceAccounts, lists the
# SVIDs the node's ztunnel holds, extracts one and reads it with openssl, and
# shows from the ztunnel logs and metrics that the traffic between the two
# workloads is mutual TLS. A last probe shows that the NetworkPolicy is
# enforced: a Pod that is not the client is refused. Its output is appended
# to the chapter's transcript as steps 9a to 9h.
#
# Run it from the guide's full-guide/ directory or the repository root, against
# a kind cluster you own (the context must start with kind-). It creates the
# namespaces istio-system and p11-04-svid and removes both, with the Istio
# install, at the end, so it exits 2 before it creates anything if either
# namespace already exists: it never tears down an Istio install it did not
# make. If a download or the SHA-256 check fails, it stops with exit 1 before
# it unpacks or runs istioctl. Needs kubectl, jq, curl, openssl and sha256sum on
# a Linux x86_64 host, and about 2 GiB of free memory for the cluster.
#
# istio-system is the one privileged namespace: istio-cni-node and ztunnel are
# node agents that need NET_ADMIN, SYS_ADMIN and hostPath volumes, which
# restricted and baseline both refuse (the registry entry is in
# security/namespace-exceptions.yaml). Everything else runs restricted.
#
# The release is 1.32.1, not the chapter's Helm pin of 1.30.7, because Istio's
# supported-releases page lists 1.32 for Kubernetes 1.33 to 1.37 and 1.30 only
# up to 1.36.
set +e

ISTIO_VERSION=1.32.1
# The SHA-256 of istioctl-1.32.1-linux-amd64.tar.gz, as published beside it on
# the Istio 1.32.1 release page.
ISTIOCTL_SHA256=a658dc3b11cfcf765f4c7511a4be6783330825d19c16c2d518cdba6d7d9575ad
REL=https://github.com/istio/istio/releases/download/$ISTIO_VERSION
NS=p11-04-svid
TRUST_DOMAIN=cluster.local
# Images, pinned by digest. The tag each digest was resolved from is in the
# comment.
PILOT=docker.io/istio/pilot@sha256:7ab71cdb23ece0dfb2af6a517e370f1d78499c28325248131e72dbd009cc636f      # 1.32.1
ZTUNNEL=docker.io/istio/ztunnel@sha256:3198862415adf48452464d5516b6ca47cf0a7f6cbe3ea384d4b9367635ebcab8  # 1.32.1
CNI=docker.io/istio/install-cni@sha256:b2f8f37f7ace812cd6848e03f63735e5da77e72456778fbb8dc6a427d7928d6f   # 1.32.1
NGINX=docker.io/nginxinc/nginx-unprivileged@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e # 1.31.7-alpine
CURL=docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c   # 8.24.0

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Like run, but the commands run with set -e in a subshell, and a failure
# stops the script (exit 1). The printed transcript is the same as run's.
must() {
  local cmd rc
  cmd=$(cat)
  printf '$ %s\n' "$cmd"
  (set -e; eval "$cmd") 2>&1
  rc=$?
  echo
  [ "$rc" -eq 0 ] || { echo "stopping: a step that must pass failed (exit $rc)" >&2; exit 1; }
}

ctx=$(kubectl config current-context 2>/dev/null)
case $ctx in
  kind-*) ;;
  *) echo "refusing to run: the context is '$ctx', not a kind cluster" >&2; exit 2 ;;
esac
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || { echo "this lab pins the linux-amd64 istioctl" >&2; exit 2; }

# The cleanup at the end deletes both namespaces and the Istio install, so
# refuse to start if either namespace is already there.
for n in istio-system "$NS"; do
  if kubectl get namespace "$n" >/dev/null 2>&1; then
    echo "refusing to run: namespace $n already exists, and this script deletes it at the end" >&2
    exit 2
  fi
done

work=$(mktemp -d)
export ISTIO_VERSION ISTIOCTL_SHA256 REL NS TRUST_DOMAIN PILOT ZTUNNEL CNI NGINX CURL work
export PATH="$work/bin:$PATH"

cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  kubectl delete namespace "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
  istioctl uninstall --purge -y >/dev/null 2>&1
  kubectl delete namespace istio-system --ignore-not-found --wait=true >/dev/null 2>&1
  [ -n "$PF" ] && kill "$PF" 2>/dev/null
  rm -rf "$work"
}
PF=
trap cleanup EXIT

echo '## step 9a: istioctl at the pinned release, checked against the published SHA-256'
must <<'CMD'
mkdir -p "$work/dl" "$work/bin"
curl -fsSL -o "$work/dl/istioctl.tar.gz" "$REL/istioctl-$ISTIO_VERSION-linux-amd64.tar.gz"
curl -fsSL -o "$work/dl/istioctl.tar.gz.sha256" "$REL/istioctl-$ISTIO_VERSION-linux-amd64.tar.gz.sha256"
echo "published: $(cut -d' ' -f1 "$work/dl/istioctl.tar.gz.sha256")"
echo "pinned:    $ISTIOCTL_SHA256"
echo "$ISTIOCTL_SHA256  $work/dl/istioctl.tar.gz" | sha256sum -c -
CMD
# The step above stops on a file that is not the pinned one. This silent gate
# also stops when the pin is not what the release publishes.
[ "$(cut -d' ' -f1 "$work/dl/istioctl.tar.gz.sha256")" = "$ISTIOCTL_SHA256" ] \
  || { rm -f "$work/dl/istioctl.tar.gz"; echo "the pinned istioctl SHA-256 is not the published one; stopping" >&2; exit 1; }
must <<'CMD'
tar -xzf "$work/dl/istioctl.tar.gz" -C "$work/bin" istioctl
istioctl version --remote=false
CMD

echo '## step 9b: install Istio ambient into a namespace labelled privileged for the node agents'
run <<'CMD'
kubectl create namespace istio-system
# Node agents need NET_ADMIN, SYS_ADMIN and hostPath, so restricted and baseline
# both refuse them; the registry entry is security/namespace-exceptions.yaml.
kubectl label namespace istio-system \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged
kubectl get namespace istio-system -L pod-security.kubernetes.io/enforce
CMD
run <<'CMD'
istioctl install --skip-confirmation --set profile=ambient \
  --set values.pilot.image="$PILOT" \
  --set values.ztunnel.image="$ZTUNNEL" \
  --set values.cni.image="$CNI" \
  --set components.pilot.k8s.resources.requests.cpu=100m \
  --set components.pilot.k8s.resources.requests.memory=256Mi \
  --set components.pilot.k8s.resources.limits.memory=1Gi
CMD
run <<'CMD'
kubectl -n istio-system rollout status daemonset/ztunnel --timeout=180s
kubectl -n istio-system rollout status daemonset/istio-cni-node --timeout=180s
kubectl -n istio-system rollout status deployment/istiod --timeout=180s
kubectl -n istio-system get pods
CMD
run <<'CMD'
kubectl -n istio-system get daemonset,deployment -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
CMD

echo "## step 9c: a restricted test namespace, enrolled in ambient, with two workloads"
cat > "$work/app.yaml" <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: latest
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: latest
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: latest
    istio.io/dataplane-mode: ambient
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: web, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: client, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: web
          image: $NGINX
          ports: [{containerPort: 8080}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: $NS}
spec:
  selector: {app: web}
  ports: [{port: 8080, targetPort: 8080}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: client, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: client}}
  template:
    metadata: {labels: {app: client}}
    spec:
      serviceAccountName: client
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 100
        runAsGroup: 101
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: client
          image: $CURL
          command: ["/bin/sh", "-c"]
          args:
            - 'while true; do curl -sS -o /dev/null -w "%{http_code}\n" http://web:8080/; sleep 2; done'
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 16Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: web-from-client, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: web}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: client}}}]
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 15008}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: client-to-web-and-dns, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: web}}}]
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 15008}
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML
run <<'CMD'
kubectl apply -f "$work/app.yaml"
kubectl -n "$NS" rollout status deployment/web --timeout=180s
kubectl -n "$NS" rollout status deployment/client --timeout=180s
CMD
run <<'CMD'
kubectl get namespace "$NS" -L pod-security.kubernetes.io/enforce -L istio.io/dataplane-mode
kubectl -n "$NS" get pods -o custom-columns=NAME:.metadata.name,SA:.spec.serviceAccountName,CONTAINERS:'.spec.containers[*].name'
CMD
run <<'CMD'
kubectl -n "$NS" exec deploy/web -- id
kubectl -n "$NS" exec deploy/client -- id
CMD
run <<'CMD'
sleep 6
kubectl -n "$NS" logs deploy/client --tail=3
CMD

# Poll until the node's ztunnel holds a certificate for both identities.
ZT=$(kubectl -n istio-system get pod -l app=ztunnel -o jsonpath='{.items[0].metadata.name}')
export ZT
for _ in $(seq 1 30); do
  n=$(istioctl ztunnel-config certificates "$ZT.istio-system" 2>/dev/null | grep -c "ns/$NS/sa/.*Leaf")
  [ "$n" -ge 2 ] && break
  sleep 2
done

echo '## step 9d: the SVIDs the node ztunnel holds'
run <<'CMD'
istioctl ztunnel-config certificates "$ZT.istio-system"
CMD

echo '## step 9e: one SVID, read with openssl'
run <<'CMD'
istioctl ztunnel-config certificates "$ZT.istio-system" -o json > "$work/certs.json"
jq -r '[paths | map(if type == "number" then "[]" else . end) | join(".")] | unique[]' "$work/certs.json" | head -40
CMD
ID="spiffe://$TRUST_DOMAIN/ns/$NS/sa/client"
export ID
# The JSON holds each PEM base64-encoded once more, so it is decoded here.
run <<'CMD'
jq -r --arg id "$ID" '.[] | select(.identity == $id) | .certChain[0].pem' "$work/certs.json" | base64 -d > "$work/client.pem"
jq -r --arg id "$ID" '.[] | select(.identity == $id) | .rootCerts[0].pem' "$work/certs.json" | base64 -d > "$work/root.pem"
echo "identity asked for: $ID"
head -n 1 "$work/client.pem"
CMD
run <<'CMD'
openssl x509 -in "$work/client.pem" -noout -subject -issuer -serial -dates
openssl x509 -in "$work/client.pem" -noout -ext subjectAltName,keyUsage,extendedKeyUsage
CMD
run <<'CMD'
nb=$(date -d "$(openssl x509 -in "$work/client.pem" -noout -startdate | cut -d= -f2)" +%s)
na=$(date -d "$(openssl x509 -in "$work/client.pem" -noout -enddate | cut -d= -f2)" +%s)
echo "lifetime: $(( (na - nb) / 3600 )) hours $(( (na - nb) % 3600 / 60 )) minutes"
openssl verify -CAfile "$work/root.pem" "$work/client.pem"
CMD

echo '## step 9f: the traffic between the two workloads is mutual TLS'
run <<'CMD'
istioctl ztunnel-config workloads "$ZT.istio-system" | grep -E "NAMESPACE|$NS"
CMD
run <<'CMD'
for d in outbound inbound; do
  echo "-- $d"
  kubectl -n istio-system logs "$ZT" | grep "access.*connection complete" | grep "src.namespace=\"$NS\"" | grep "direction=\"$d\"" | tail -n 1 |
    grep -o -E 'src.workload="[^"]*"|src.identity="[^"]*"|dst.addr=[^ ]*|dst.hbone_addr=[^ ]*|dst.workload="[^"]*"|dst.identity="[^"]*"|direction="[^"]*"'
done
CMD
kubectl -n istio-system port-forward "pod/$ZT" 25020:15020 > /dev/null 2>&1 &
PF=$!
sleep 4
run <<'CMD'
curl -s http://127.0.0.1:25020/metrics | grep '^istio_tcp_connections_opened_total' | grep "$NS" |
  sed -E 's/,(destination_(app|canonical_revision|canonical_service|cluster|version|service_name|service_namespace|workload_namespace|region|zone)|source_(app|canonical_revision|canonical_service|cluster|version|workload_namespace|region|zone)|request_protocol|response_flags)="[^"]*"//g'
CMD
kill "$PF" 2>/dev/null
PF=

echo '## step 9g: a Pod that is not the client is refused, so the NetworkPolicy is enforced'
run <<'CMD'
kubectl apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: stranger
  namespace: $NS
  labels: {app: stranger}
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 100
    runAsGroup: 101
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: stranger
      image: $CURL
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: stranger-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: stranger}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: web}}}]
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 15008}
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
      ports:
        - {protocol: UDP, port: 53}
        - {protocol: TCP, port: 53}
YAML
kubectl -n "$NS" wait --for=condition=Ready pod/stranger --timeout=120s
CMD
run <<'CMD'
echo "-- the client, which web-from-client allows"
kubectl -n "$NS" exec deploy/client -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "-- stranger, labelled app=stranger"
kubectl -n "$NS" exec stranger -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "exit code: $?"
CMD
run <<'CMD'
kubectl -n "$NS" label pod stranger app=client --overwrite
sleep 5
echo "-- stranger, now labelled app=client"
kubectl -n "$NS" exec stranger -- curl -sS -m 8 -o /dev/null -w "%{http_code}\n" http://web:8080/
echo "exit code: $?"
CMD

echo '## step 9h: tear down what the lab created'
run <<'CMD'
kubectl delete namespace "$NS" --wait=true
istioctl uninstall --purge -y 2>&1 | tail -n 2
kubectl delete namespace istio-system --wait=true
CMD
cleaned=1
rm -rf "$work"
echo '## done'
