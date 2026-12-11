#!/usr/bin/env bash
# Chapter 10.08: Self-managed and bare metal. Tier A (kind, on a Linux host
# with Docker).
#
# Part 1 gives a kind cluster what a cloud gives a Service of type
# LoadBalancer. It shows the Service stuck at <pending>, installs MetalLB 0.16.2
# in layer 2 mode from its Helm chart (the chart's archive is checked against
# its published SHA-256 first), hands it one address from the kind Docker
# network, and reaches the app from the host through that address. The speaker
# needs host networking, so its namespace is the one namespace in this lab at
# the privileged level, with audit and warn left at restricted. It also shows,
# on purpose, the Pod Security warnings a restricted namespace gives the
# speaker, and a second Service that stays pending when the pool is empty.
#
# Part 2 runs Talos Linux 1.14.8 as Docker containers with talosctl: an
# immutable, API-only node OS. It downloads talosctl at a pinned release and
# checks it against the release's sha256sum.txt. It creates a cluster of one
# control plane and one worker named p10-08-talos, patches its Pod Security
# default to restricted, reads the node through the Talos API (no shell, no
# SSH), shows the API refusing a caller with no client certificate, shows
# Kubernetes refusing a privileged Pod, and tries an OS upgrade, which a
# container node does not support. It then destroys the cluster.
#
# Part 1 runs only against a kind cluster you own: the kubectl context must
# start with kind-. It writes namespaces p10-08-app and p10-08-metallb, one
# Helm release, and the MetalLB custom resource definitions and webhook that
# release owns, and it removes them all. Part 2 uses Docker and its own
# kubeconfig, TALOSCONFIG and state directory in a temporary directory; it
# never changes your kubectl context. Nothing here reaches a cloud: the only
# network use is pulling images and downloading the pinned releases.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

NS_APP=p10-08-app
NS_LB=p10-08-metallb
RELEASE=metallb
TALOS_NAME=p10-08-talos

# Pinned releases. Each is checked against a published SHA-256 before use.
TALOS_VERSION=v1.14.8
TALOS_SHA_AMD64=cb13f4841d9c41763bf5e95a8a069bfac5d5e914bb99d4d0f3d53ce3b63a7ece
TALOS_SHA_ARM64=8ccbb38dce92262f72f1f520b19c64c1f74cae9f21e3419f86aaf170cb0083b0
METALLB_CHART_VERSION=0.16.2
METALLB_CHART_SHA=96667a810bdf9b9d1e6d320af16a4e66c63ba56301bc21005e645cd7a1c298a4

# Third-party images, by digest. The tag is in the comment.
# quay.io/metallb/controller:v0.16.2
METALLB_CONTROLLER='v0.16.2@sha256:34a6f107f29c4fc6e9d084a7f3bdb781aae7b5ee2b534195a2775ab68c09c503'
# quay.io/metallb/speaker:v0.16.2
METALLB_SPEAKER='v0.16.2@sha256:01666518b091a6651d68891c802db84b2219495d7e0e41c2e61c46f9976be231'
# registry.k8s.io/e2e-test-images/agnhost:2.53
AGNHOST='registry.k8s.io/e2e-test-images/agnhost@sha256:99c6b4bb4a1e1df3f0b3752168c89358794d02258ebebc26bf21c29399011a85'
# ghcr.io/siderolabs/talos:v1.14.8
TALOS_IMAGE='ghcr.io/siderolabs/talos:v1.14.8@sha256:3d5d3cc018e576651eeaa7e8175bce485baa96d522d17676510d3ec17b8d87b5'

work=$(mktemp -d) && cd "$work" || exit 1
have_cluster=0
talos_made=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kubectl delete ns "$NS_APP" --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall "$RELEASE" -n "$NS_LB" >/dev/null 2>&1
    kubectl delete ns "$NS_LB" --ignore-not-found --wait=false >/dev/null 2>&1
  fi
  if [ "$talos_made" = 1 ]; then
    TALOSCONFIG="$work/talosconfig" "$work/bin/talosctl" cluster destroy \
      --name "$TALOS_NAME" --state "$work/talos-state" >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  arch=amd64; talos_sha=$TALOS_SHA_AMD64 ;;
  Linux-aarch64) arch=arm64; talos_sha=$TALOS_SHA_ARM64 ;;
  *) echo "this lab needs a Linux host with Docker: $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
have_cluster=1

echo '## part 1: a LoadBalancer address without a cloud'

echo '## step 1: the cluster, and the tools'
run <<'CMD'
kubectl get nodes
CMD
run <<'CMD'
helm version --short
CMD

# The kind Docker network. MetalLB takes one address from its top end.
subnet=$(docker network inspect kind -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/16$')
if [ -z "$subnet" ]; then echo 'the kind network has no IPv4 /16 subnet' >&2; exit 2; fi
prefix=${subnet%.*.*}
pool_addr="$prefix.255.200/32"

cat >app.yaml <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS_APP
  labels:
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
  name: web
  namespace: $NS_APP
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: $NS_APP
  labels:
    app.kubernetes.io/name: web
spec:
  replicas: 2
  selector:
    matchLabels:
      app.kubernetes.io/name: web
  template:
    metadata:
      labels:
        app.kubernetes.io/name: web
    spec:
      serviceAccountName: web
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          # registry.k8s.io/e2e-test-images/agnhost:2.53
          image: $AGNHOST
          args: ["netexec", "--http-port=8080"]
          ports:
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /hostname
              port: http
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests:
              cpu: 50m
              memory: 32Mi
            limits:
              memory: 64Mi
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
  name: web
  namespace: $NS_APP
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: web
  ports:
    - name: http
      port: 80
      targetPort: http
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS_APP
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-http-from-the-kind-network
  namespace: $NS_APP
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: web
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - ipBlock:
            cidr: $subnet
      ports:
        - protocol: TCP
          port: 8080
YAML

echo '## step 2: an app and a Service of type LoadBalancer; nothing in a kind cluster implements it'
run <<'CMD'
kubectl apply -f app.yaml
CMD
run <<'CMD'
kubectl -n p10-08-app rollout status deployment/web --timeout=180s
CMD
sleep 10
run <<'CMD'
kubectl -n p10-08-app get svc
CMD

echo '## step 3: download the MetalLB chart and check it against its published SHA-256'
chart_url="https://github.com/metallb/metallb/releases/download/metallb-chart-$METALLB_CHART_VERSION/metallb-$METALLB_CHART_VERSION.tgz"
run <<CMD
curl -fsSLo metallb-$METALLB_CHART_VERSION.tgz $chart_url && curl -fsSLo index.yaml https://metallb.github.io/metallb/index.yaml
CMD
run <<'CMD'
awk -v v="$METALLB_CHART_VERSION" '/^    digest: /{d=$2} $0 == "    version: " v {print "published digest for " v ": " d; exit}' index.yaml
CMD
run <<'CMD'
echo "pinned in this script:   $METALLB_CHART_SHA"
echo "$METALLB_CHART_SHA  metallb-$METALLB_CHART_VERSION.tgz" | sha256sum -c -
CMD
published=$(awk -v v="$METALLB_CHART_VERSION" '/^    digest: /{d=$2} $0 == "    version: " v {print d; exit}' index.yaml)
if [ "$published" != "$METALLB_CHART_SHA" ] || ! echo "$METALLB_CHART_SHA  metallb-$METALLB_CHART_VERSION.tgz" | sha256sum -c - >/dev/null 2>&1; then
  echo 'the chart does not match its published digest; stopping' >&2
  exit 2
fi

cat >metallb-values.yaml <<YAML
crds:
  enabled: true
frrk8s:
  enabled: false
networkpolicies:
  enabled: true
  defaultDeny: true
controller:
  image:
    # quay.io/metallb/controller:v0.16.2
    tag: $METALLB_CONTROLLER
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    fsGroup: 65534
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
speaker:
  image:
    # quay.io/metallb/speaker:v0.16.2
    tag: $METALLB_SPEAKER
  frr:
    enabled: false
  securityContext:
    seccompProfile:
      type: RuntimeDefault
  resources:
    requests:
      cpu: 25m
      memory: 64Mi
    limits:
      memory: 128Mi
YAML

echo '## step 4: deliberate: the speaker, dry-run into a restricted namespace, draws Pod Security warnings'
run <<'CMD'
helm template metallb metallb-0.16.2.tgz -n p10-08-app -f metallb-values.yaml --show-only templates/speaker.yaml | kubectl apply --dry-run=server -f -
CMD

echo '## step 5: label the namespace first, then install; only enforce is privileged'
run <<'CMD'
kubectl create namespace p10-08-metallb
kubectl label namespace p10-08-metallb pod-security.kubernetes.io/enforce=privileged pod-security.kubernetes.io/enforce-version=v1.37 pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/audit-version=v1.37 pod-security.kubernetes.io/warn=restricted pod-security.kubernetes.io/warn-version=v1.37
CMD
run <<'CMD'
helm install metallb metallb-0.16.2.tgz -n p10-08-metallb -f metallb-values.yaml --wait --timeout 5m 2>&1 | grep -v -E '^(NAME|LAST DEPLOYED|NAMESPACE|STATUS|REVISION|TEST SUITE|NOTES)' | head -20
CMD

echo '## step 6: what runs, and the default-deny policies the chart installed'
kubectl -n "$NS_LB" rollout status daemonset/metallb-speaker --timeout=120s >/dev/null 2>&1
run <<'CMD'
kubectl -n p10-08-metallb get deployment,daemonset,networkpolicy
CMD

cat >pool.yaml <<YAML
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: p10-08-pool
  namespace: $NS_LB
spec:
  addresses:
    - $pool_addr
  autoAssign: true
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: p10-08-l2
  namespace: $NS_LB
spec:
  ipAddressPools:
    - p10-08-pool
YAML

echo '## step 7: one address from the kind network, announced in layer 2'
# The validating webhook may need a moment after the rollout, so retry.
run <<'CMD'
for i in 1 2 3 4 5 6 7 8 9 10; do kubectl apply -f pool.yaml && break; sleep 3; done
CMD

echo '## step 8: the Service that waited now has an address'
for i in $(seq 1 60); do
  lb=$(kubectl -n "$NS_APP" get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null)
  [ -n "$lb" ] && break
  sleep 2
done
run <<'CMD'
kubectl -n p10-08-app get svc web
CMD

echo '## step 9: reach the app from the host through that address'
run <<'CMD'
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
for i in $(seq 1 30); do curl -sf --max-time 3 "http://$lb/hostname" >/dev/null && break; sleep 2; done
for i in 1 2 3 4 5 6; do curl -sf --max-time 5 "http://$lb/hostname"; echo; done | sort | uniq -c
CMD

echo '## step 10: which node announces the address'
run <<'CMD'
kubectl -n p10-08-metallb get servicel2statuses.metallb.io -o custom-columns=SERVICE:.status.serviceName,NAMESPACE:.status.serviceNamespace,NODE:.status.node
CMD

cat >second.yaml <<YAML
apiVersion: v1
kind: Service
metadata:
  name: web-second
  namespace: $NS_APP
spec:
  type: LoadBalancer
  selector:
    app.kubernetes.io/name: web
  ports:
    - name: http
      port: 80
      targetPort: http
YAML

echo '## step 11: the host learned the address as the MAC address of that node'
run <<'CMD'
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
echo "host's neighbour entry: $(ip neigh show "$lb" | awk '{print $1, $2, $3, $4, $5}')"
echo "node container's MAC:   $(docker inspect -f '{{(index .NetworkSettings.Networks "kind").MacAddress}}' "$node")"
CMD

echo '## step 12: deliberate: a second Service asks for an address, and the pool of one is empty'
run <<'CMD'
kubectl apply -f second.yaml
CMD
sleep 8
run <<'CMD'
kubectl -n p10-08-app get svc web-second
CMD
run <<'CMD'
kubectl -n p10-08-app describe svc web-second | sed -n '/^Events:/,$p'
CMD

echo '## step 13: drill: delete the speaker, then confirm the address answers again'
run <<'CMD'
kubectl -n p10-08-metallb delete pod -l app.kubernetes.io/component=speaker --wait=true
CMD
run <<'CMD'
kubectl -n p10-08-metallb rollout status daemonset/metallb-speaker --timeout=120s
CMD
run <<'CMD'
lb=$(kubectl -n p10-08-app get svc web -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
for i in $(seq 1 30); do curl -s --max-time 3 "http://$lb/hostname" >/dev/null && { echo "answered on probe $i"; break; }; sleep 2; done
CMD

echo '## part 2: Talos Linux as Docker containers'

echo '## step 14: download talosctl at a pinned release and check it against sha256sum.txt'
mkdir -p bin
talos_base="https://github.com/siderolabs/talos/releases/download/$TALOS_VERSION"
run <<CMD
curl -fsSLo bin/talosctl $talos_base/talosctl-linux-$arch && curl -fsSLo sha256sum.txt $talos_base/sha256sum.txt
CMD
run <<'CMD'
grep " talosctl-linux-$arch\$" sha256sum.txt | sed "s/talosctl-linux-$arch/bin\/talosctl/" | sha256sum -c -
CMD
if ! grep " talosctl-linux-$arch\$" sha256sum.txt | grep -q "^$talos_sha " || \
   ! echo "$talos_sha  bin/talosctl" | sha256sum -c - >/dev/null 2>&1; then
  echo 'talosctl does not match the release checksum; stopping' >&2
  exit 2
fi
chmod +x bin/talosctl
export PATH="$work/bin:$PATH"
export TALOSCONFIG="$work/talosconfig"
run <<'CMD'
talosctl version --client --short
CMD

cat >pss-legacy.yaml <<'YAML'
cluster:
  apiServer:
    admissionControl:
      - name: PodSecurity
        configuration:
          apiVersion: pod-security.admission.config.k8s.io/v1
          kind: PodSecurityConfiguration
          defaults:
            enforce: restricted
            enforce-version: latest
            audit: restricted
            audit-version: latest
            warn: restricted
            warn-version: latest
          exemptions:
            usernames: []
            runtimeClasses: []
            namespaces: [kube-system]
YAML

cat >pss.yaml <<'YAML'
apiVersion: v1alpha1
kind: KubeAdmissionControlConfig
name: PodSecurity
configuration:
  apiVersion: pod-security.admission.config.k8s.io/v1
  kind: PodSecurityConfiguration
  defaults:
    enforce: restricted
    enforce-version: latest
    audit: restricted
    audit-version: latest
    warn: restricted
    warn-version: latest
  exemptions:
    usernames: []
    runtimeClasses: []
    namespaces: [kube-system]
YAML

echo '## step 15: deliberate: the older form of the Pod Security patch fails validation on Talos 1.14'
run <<'CMD'
talosctl gen config p10-08 https://127.0.0.1:6443 --config-patch-control-plane @pss-legacy.yaml --output-dir gen-legacy --force >/dev/null && talosctl validate --config gen-legacy/controlplane.yaml --mode container
CMD

echo '## step 16: the same default as a KubeAdmissionControlConfig document validates'
run <<'CMD'
talosctl gen config p10-08 https://127.0.0.1:6443 --config-patch-control-plane @pss.yaml --output-dir gen-doc --force >/dev/null && talosctl validate --config gen-doc/controlplane.yaml --mode container
CMD

echo '## step 17: create the cluster with that patch'
talos_made=1
# EXPLORING: variant A (apiVersion v1), then variant B (v1alpha1), then no patch.
talos_up() { KUBECONFIG="$work/talos.kubeconfig" kubectl get nodes >/dev/null 2>&1; }
talos_logs() {
  id=$(talosctl -n 10.5.0.2 -e 10.5.0.2 containers -k 2>/dev/null | grep -o 'kube-system/kube-apiserver-[^ ]*:kube-apiserver:[0-9a-f]*' | head -1)
  echo "container: $id"
  talosctl -n 10.5.0.2 -e 10.5.0.2 logs --namespace cri "$id" --tail 20 2>&1 | cut -c1-400
}
cp pss.yaml pss-a.yaml
sed 's#pod-security.admission.config.k8s.io/v1$#pod-security.admission.config.k8s.io/v1alpha1#' pss.yaml > pss-b.yaml
patch=pss-a.yaml
for variant in a b; do
  echo "## EXPLORING: variant $variant"
  run <<CMD
KUBECONFIG="\$work/talos.kubeconfig" timeout 150 talosctl cluster create docker --name p10-08-talos --state "\$work/talos-state" --talosconfig-destination "\$work/talosconfig" --image "\$TALOS_IMAGE" --workers 1 --config-patch-controlplanes @pss-$variant.yaml 2>&1 | tail -n 2 | cut -c1-200
CMD
  if talos_up; then echo "variant $variant came up"; break; fi
  echo "variant $variant did not come up"
  run <<'CMD'
talos_logs
CMD
  talosctl cluster destroy --name p10-08-talos --state "$work/talos-state" >/dev/null 2>&1
done
if ! talos_up; then
  echo '## EXPLORING: no patch'
  run <<'CMD'
KUBECONFIG="$work/talos.kubeconfig" timeout 300 talosctl cluster create docker --name p10-08-talos --state "$work/talos-state" --talosconfig-destination "$work/talosconfig" --image "$TALOS_IMAGE" --workers 1 2>&1 | tail -n 3 | cut -c1-200
CMD
fi

echo '## step 18: the nodes, as Kubernetes sees them'
run <<'CMD'
kubectl --kubeconfig "$work/talos.kubeconfig" get nodes -o wide
CMD

echo '## step 19: the node, as the Talos API sees it'
run <<'CMD'
talosctl cluster show --name p10-08-talos --state "$work/talos-state"
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 version
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 service
CMD

echo '## step 20: the OS has no shell and no SSH; it is read through the API'
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/os-release
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 list /
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 list /usr/bin | grep -c -E '^(sh|bash|ash|ssh|sshd)$'
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 read /etc/ssh/sshd_config
CMD
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 read /proc/mounts | grep -E '^overlay / ' | cut -c1-40
CMD

echo '## step 21: the Pod Security default came from the machine config'
run <<'CMD'
talosctl -n 10.5.0.2 -e 10.5.0.2 get admissioncontrolconfigs.kubernetes.talos.dev admission-control -o yaml | grep -E 'enforce|audit|warn|namespaces' | head -12
CMD

echo '## step 22: deliberate: a caller with no client certificate is refused by the Talos API'
run <<'CMD'
curl -sS -k --max-time 10 https://10.5.0.2:50000/ ; echo "curl exit code: $?"
CMD

echo '## step 23: deliberate: a privileged Pod is refused by Kubernetes on the Talos cluster'
run <<'CMD'
kubectl --kubeconfig "$work/talos.kubeconfig" create namespace p10-08-probe
kubectl --kubeconfig "$work/talos.kubeconfig" -n p10-08-probe run privileged --image="$AGNHOST" --privileged --dry-run=server
CMD

echo '## step 24: deliberate: an OS upgrade on a container node, which Talos does not support'
run <<'CMD'
talosctl -n 10.5.0.3 -e 10.5.0.2 upgrade 2>&1 | head -5
CMD

echo '## step 25: destroy the Talos cluster'
run <<'CMD'
talosctl cluster destroy --name p10-08-talos --state "$work/talos-state" 2>&1 | tail -n 8
CMD
talos_made=0
run <<'CMD'
docker ps -a --filter name=p10-08-talos --format '{{.Names}}' | wc -l
CMD

echo '## step 26: clean up the kind cluster'
run <<'CMD'
kubectl delete ns p10-08-app --wait=false
CMD
run <<'CMD'
helm uninstall metallb -n p10-08-metallb
CMD
run <<'CMD'
kubectl delete ns p10-08-metallb --wait=false
CMD
for i in $(seq 1 30); do [ "$(kubectl get crd -o name | grep -c metallb.io)" = 0 ] && break; sleep 2; done
run <<'CMD'
kubectl get crd -o name | grep -c metallb.io
CMD
