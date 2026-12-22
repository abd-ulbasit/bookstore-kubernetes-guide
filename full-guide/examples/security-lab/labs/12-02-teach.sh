#!/usr/bin/env bash
# Lab 12.02, steps 6i to 6l: correct the template and recreate the Pod. Tier A
# (kind).
#
# What it shows. Step 6f of labs/12-02-dra.sh leaves a Pod Pending because its
# ResourceClaimTemplate asks for more memory than any device has. This script
# builds the same fault, then fixes it: the API server refuses a change to the
# template's spec and to the Pod's claim reference, a replaced template does not
# change the claim already generated for the Pod, and only a recreated Pod gets
# a claim from the corrected template, an allocated device and Running.
#
# What it creates. In a kind cluster you own, run from any directory (it reads
# no file of the repository): the same namespaces as step 6, p12-02-dra-driver,
# labelled privileged because the driver's kubelet plugin runs a privileged
# container with hostPath mounts (enforce privileged, audit and warn
# restricted), and p12-02-dra, labelled restricted, with its own ServiceAccount
# (no token mounted) and a default-deny NetworkPolicy; one Helm release of
# dra-example-driver (fake GPUs, no hardware); one cluster-scoped DeviceClass,
# p12-02-large-gpu. It refuses to run unless the kubectl context starts with
# kind-, or if either namespace or class already exists. It deletes all of it at
# the end, and again on exit. Nothing reaches a cloud.
#
# Pins. The chart and image of step 6 (chart 0.5.0 by OCI digest, so Helm fails
# the pull on a mismatch; driver and test images by digest). No tool is
# downloaded: kubectl, helm and jq come from your PATH and the script prints
# their versions. docker is used only for the footprint line at the end.
set +e

NS_DRIVER=p12-02-dra-driver
NS=p12-02-dra
CLASS=p12-02-large-gpu
CHART=oci://registry.k8s.io/dra-example-driver/charts/dra-example-driver
CHART_DIGEST=sha256:5f91e55ba97d985b12567c5cba90b15da8f23f507ac11f2ae20f75cd90d7f417 # chart 0.5.0
DRIVER_IMAGE_TAG='v0.5.0@sha256:c1488eb51e086bd6b885a667c7d059382844e54e5917a71bcf734c04edfbb62f'
DRIVER=gpu.example.com
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 # 1.36

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $*" >&2; exit 1; }

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
for c in "$CLASS" "$DRIVER"; do
  kubectl get deviceclass "$c" >/dev/null 2>&1 && { echo "refusing to run: DeviceClass $c already exists, and the lab would delete it" >&2; exit 2; }
done
for n in "$NS" "$NS_DRIVER"; do
  kubectl get namespace "$n" >/dev/null 2>&1 && { echo "refusing to run: namespace $n already exists" >&2; exit 2; }
done

work=$(mktemp -d) && cd "$work" || exit 1
export NS NS_DRIVER CLASS CHART CHART_DIGEST DRIVER_IMAGE_TAG DRIVER BUSYBOX

cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  kubectl delete namespace "$NS" --wait=true >/dev/null 2>&1
  helm uninstall dra-example-driver -n "$NS_DRIVER" --wait >/dev/null 2>&1
  kubectl delete namespace "$NS_DRIVER" --wait=true >/dev/null 2>&1
  kubectl delete deviceclass "$CLASS" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# Poll a command quietly until it prints something, for up to N seconds.
until_output() { local t=$1; shift; local i out; for i in $(seq 1 "$t"); do out=$("$@" 2>/dev/null); [ -n "$out" ] && return 0; sleep 1; done; echo "timed out after ${t}s waiting for: $*"; return 1; }

# The namespaces, the driver, the class and the workload identity of step 6,
# set up again without output (steps 6b to 6d show these commands).
for n in "$NS" "$NS_DRIVER"; do kubectl create namespace "$n" >/dev/null || fail "namespace $n"; done
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null || fail "labels"
kubectl label namespace p12-02-dra-driver pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted --overwrite >/dev/null || fail "labels"
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS_DRIVER" \
  --set image.tag="$DRIVER_IMAGE_TAG" --set deviceClass.extendedResourceName=example.com/gpu \
  --wait --timeout 300s >"$work/helm.log" 2>&1 || { cat "$work/helm.log" >&2; kubectl get pods,events -n "$NS_DRIVER" >&2; fail "helm install"; }
until_output 90 kubectl get resourceslices -o name || fail "no ResourceSlice"
kubectl apply -f - >/dev/null <<YAML || fail "class and workload setup"
apiVersion: resource.k8s.io/v1
kind: DeviceClass
metadata:
  name: $CLASS
spec:
  selectors:
    - cel:
        expression: |-
          device.driver == '$DRIVER' &&
          device.attributes['$DRIVER'].model == 'LATEST-GPU-MODEL' &&
          device.capacity['$DRIVER'].memory.compareTo(quantity('64Gi')) >= 0
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: dra-lab
  namespace: $NS
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $NS
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
YAML

template() { # minimum memory
  cat <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: huge-gpu
  namespace: $NS
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: $CLASS
            selectors:
              - cel:
                  expression: device.capacity['$DRIVER'].memory.compareTo(quantity('$1')) >= 0
YAML
}
template 100Gi > impossible.yaml
template 80Gi > fixed.yaml
cat > huge.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: huge-pod
  namespace: $NS
spec:
  serviceAccountName: dra-lab
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $BUSYBOX # busybox 1.36
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_|KUBERNETES_NODE)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
        claims:
          - name: gpu
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
  resourceClaims:
    - name: gpu
      resourceClaimTemplateName: huge-gpu
YAML

echo '## step 6i: the same Pending Pod, and what its claim asks for'
run <<'CMD'
kubectl version | grep -E 'Client Version|Server Version'
helm version --short
jq --version
CMD
run <<'CMD'
kubectl apply -f impossible.yaml -f huge.yaml
kubectl wait pod/huge-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod huge-pod -n "$NS"
CMD
until_output 60 kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o name
run <<'CMD'
kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
kubectl get resourceclaim -n "$NS"
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "claim \(.metadata.name) asks: \(.spec.devices.requests[0].exactly.selectors[0].cel.expression)"'
kubectl get resourceslices -o json | jq -r '.items[].spec.devices[].capacity.memory.value' | sort | uniq -c
CMD

echo '## step 6j: the template cannot be edited, and neither can the Pod'
# Deliberate: a ResourceClaimTemplate's spec is immutable.
run <<'CMD'
cat fixed.yaml
kubectl apply -f fixed.yaml
CMD
# Deliberate: the Pod's claim reference cannot be changed either.
run <<'CMD'
kubectl patch pod huge-pod -n "$NS" --type=json -p='[{"op":"replace","path":"/spec/resourceClaims/0/resourceClaimTemplateName","value":"one-gpu"}]'
CMD
# Deliberate: replacing the template leaves the Pod's existing claim as it was.
run <<'CMD'
kubectl delete resourceclaimtemplate huge-gpu -n "$NS"
kubectl apply -f fixed.yaml
CMD
sleep 15
run <<'CMD'
kubectl get pod huge-pod -n "$NS"
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "claim \(.metadata.name) asks: \(.spec.devices.requests[0].exactly.selectors[0].cel.expression)"'
CMD

echo '## step 6k: delete the Pod, create it again, and read the allocation'
run <<'CMD'
kubectl delete pod huge-pod -n "$NS" --wait=true
kubectl apply -f huge.yaml
kubectl wait pod/huge-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pod huge-pod -n "$NS"
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS"
kubectl get resourceclaim -n "$NS" -o json | jq '.items[] | {name: .metadata.name, ownedBy: (.metadata.ownerReferences[0] | .kind + "/" + .name), reservedFor: [.status.reservedFor[] | .resource + "/" + .name], allocated: [.status.allocation.devices.results[] | {request, driver, pool, device}]}'
CMD
run <<'CMD'
kubectl logs huge-pod -n "$NS"
CMD

echo '## step 6l: the footprint, then tear down'
nodes=$(kubectl get nodes -o jsonpath='{.items[*].metadata.name}')
export nodes
run <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' $nodes
cat /proc/pressure/memory
CMD
run <<'CMD'
kubectl delete namespace "$NS" --wait=true
helm uninstall dra-example-driver -n "$NS_DRIVER" --wait
kubectl delete namespace "$NS_DRIVER" --wait=true
kubectl delete deviceclass "$CLASS"
CMD
for i in $(seq 1 120); do [ -z "$(kubectl get resourceslices --field-selector spec.driver=$DRIVER -o name 2>/dev/null)" ] && break; sleep 1; done
cleaned=1
run <<'CMD'
kubectl get resourceslices,deviceclass,resourceclaims -A
CMD
cd / && rm -rf "$work"
echo '## done'
exit 0
