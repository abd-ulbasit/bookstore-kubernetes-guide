#!/usr/bin/env bash
# Lab 12.02, DRA steps: Dynamic Resource Allocation without a GPU. Tier A (kind).
#
# What it shows. The kubernetes-sigs dra-example-driver publishes eight fake
# GPUs per node as ResourceSlices. The lab installs it at a pinned release,
# reads the slices and the device attributes, writes a DeviceClass with a CEL
# selector, gets one device for a Pod through a ResourceClaimTemplate and reads
# the environment variables the driver injects, shares one claim between two
# containers, asks for a device that does not exist and reads the scheduler's
# event, uses up every device and reads the same event for a claim that
# matches but finds no free device, and requests the same device through an
# extended resource name. No
# real GPU and no vendor driver is involved: the driver only writes a CDI
# spec that sets environment variables.
#
# What it creates. In a kind cluster you own, run from any directory (it reads
# no file of the repository): two namespaces, p12-02-dra-driver, labelled
# privileged because the driver's kubelet plugin runs a privileged container
# with hostPath mounts (enforce privileged, audit and warn restricted), and
# p12-02-dra, labelled restricted, where the workloads run with the restricted
# fields of the authoring spec's section 1, their own ServiceAccount (no token
# mounted) and a default-deny NetworkPolicy. The driver's namespace has no
# NetworkPolicy: the kubelet plugin talks to the API server, and the lab did
# not test it under a deny. It installs one Helm release in the driver
# namespace and creates one cluster-scoped DeviceClass, p12-02-large-gpu. It
# refuses to run unless the kubectl context starts with kind-, the server is
# Kubernetes 1.37 or later, neither namespace exists, and neither the class
# p12-02-large-gpu nor the driver's class gpu.example.com exists. It deletes
# all of it at the end, and again on exit.
#
# Pins. Chart 0.5.0 of the driver, pulled by its OCI digest from registry.k8s.io;
# the driver image v0.5.0 by index digest; the test image by digest. Nothing is
# downloaded as a tool: kubectl, helm and jq come from your PATH, and their
# versions are not pinned (step 6a prints them, so a recording says which ran).
# Step 6a also needs a docker CLI that can reach the kind node container.
# Without one, only the CDI check in that step is skipped.
#
# Needs a cluster on Kubernetes 1.37 or later (the extended-resource step uses
# DRAExtendedResource, stable in 1.37; the script checks the server's minor
# version) and a container runtime with CDI turned
# on. The kind node image for 1.37.0 ships containerd 2.3.4 with CDI on; step
# 6a prints the setting. Other runtimes may need CDI enabled in their config.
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

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
minor=$(kubectl version -o json 2>/dev/null | jq -r '.serverVersion.minor // empty' | tr -dc '0-9')
if [ "${minor:-0}" -lt 37 ]; then
  echo "refusing to run: the server's minor version is '${minor:-unknown}', and the extended-resource step needs 1.37 or later" >&2
  exit 2
fi
for c in "$CLASS" "$DRIVER"; do
  if kubectl get deviceclass "$c" >/dev/null 2>&1; then
    echo "refusing to run: DeviceClass $c already exists, and the lab would delete it" >&2
    exit 2
  fi
done
for n in "$NS" "$NS_DRIVER"; do
  if kubectl get namespace "$n" >/dev/null 2>&1; then
    echo "refusing to run: namespace $n already exists" >&2
    exit 2
  fi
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

echo '## step 6a: the API version, the node runtime and the pins'
run <<'CMD'
kubectl version | grep -E 'Client Version|Server Version'
helm version --short
jq --version
CMD
run <<'CMD'
kubectl get --raw /apis/resource.k8s.io | jq -r '"preferred: " + .preferredVersion.groupVersion, "served: " + ([.versions[].version] | join(" "))'
CMD
run <<'CMD'
kubectl api-resources --api-group=resource.k8s.io --no-headers | awk '{print $1, $(NF-2), $NF}'
CMD
node=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
export node
if command -v docker >/dev/null 2>&1 && docker inspect "$node" >/dev/null 2>&1; then
run <<'CMD'
docker exec "$node" crictl info | jq -c '{enableCDI: .config.enableCDI, cdiSpecDirs: .config.cdiSpecDirs}'
docker exec "$node" containerd --version
CMD
else
  echo "skipped: no docker CLI that reaches the node container, so the CDI check did not run"
  echo
fi
run <<'CMD'
echo "chart:  $CHART@$CHART_DIGEST"
echo "driver: registry.k8s.io/dra-example-driver/dra-example-driver:$DRIVER_IMAGE_TAG"
echo "test:   $BUSYBOX"
CMD

echo '## step 6b: the driver needs privileged, the workloads do not'
run <<'CMD'
kubectl create namespace "$NS" && kubectl label namespace "$NS" \
  pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
CMD
run <<'CMD'
kubectl create namespace p12-02-dra-driver && kubectl label namespace p12-02-dra-driver \
  pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=restricted \
  pod-security.kubernetes.io/warn=restricted --overwrite
CMD
# Deliberate: the chart's kubelet plugin, checked against a restricted
# namespace. The server answers with every reason it needs more than restricted.
run <<'CMD'
helm template dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS" \
  --set image.tag="$DRIVER_IMAGE_TAG" --show-only templates/kubeletplugin.yaml |
  kubectl apply --dry-run=server -n "$NS" -f -
CMD
run <<'CMD'
helm install dra-example-driver "$CHART@$CHART_DIGEST" -n "$NS_DRIVER" \
  --set image.tag="$DRIVER_IMAGE_TAG" \
  --set deviceClass.extendedResourceName=example.com/gpu \
  --wait --timeout 240s 2>&1 | grep -E '^(Digest|NAME|NAMESPACE|STATUS|REVISION)'
CMD
run <<'CMD'
helm list -n "$NS_DRIVER" -o json | jq -r '.[] | "release \(.name) chart \(.chart) app \(.app_version) status \(.status)"'
CMD
run <<'CMD'
kubectl get daemonset,pods -n "$NS_DRIVER" -o wide --no-headers | awk '{print $1, $2, $3, $4}'
CMD
run <<'CMD'
kubectl get pods -n "$NS_DRIVER" -o jsonpath='{range .items[*].status.containerStatuses[*]}{.image}{"\n"}{.imageID}{"\n"}{end}'
CMD
run <<'CMD'
kubectl get daemonset dra-example-driver-kubeletplugin -n "$NS_DRIVER" -o json |
  jq -r '.spec.template.spec | "privileged: \(.containers[0].securityContext.privileged)", "hostPath volumes: \([.volumes[].hostPath.path] | join(" "))"'
CMD

echo '## step 6c: the ResourceSlices the driver publishes'
until_output 90 kubectl get resourceslices -o name
run <<'CMD'
kubectl get resourceslices
CMD
run <<'CMD'
kubectl get resourceslices -o json | jq -r '.items[] | "driver \(.spec.driver) node \(.spec.nodeName) pool \(.spec.pool.name) devices \(.spec.devices | length)"'
CMD
run <<'CMD'
kubectl get resourceslices -o json | jq '.items[0].spec.devices[0]'
CMD
run <<'CMD'
kubectl get resourceslices -o json | jq -r '.items[].spec.devices[] | [.name, .attributes.model.string, .attributes.driverVersion.version, .capacity.memory.value] | @tsv'
CMD
run <<'CMD'
kubectl get deviceclass
CMD
run <<'CMD'
kubectl get deviceclass "$DRIVER" -o jsonpath='{.spec.selectors[0].cel.expression}{"\n"}{.spec.extendedResourceName}{"\n"}'
CMD

echo '## step 6d: a DeviceClass with a CEL selector, a claim template and one device'
cat > class.yaml <<YAML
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
YAML
# Deliberate: the API server compiles the CEL expression, so a mistyped field
# name is refused at apply time and never reaches the scheduler.
sed "s/device.driver ==/device.drivr ==/" class.yaml > class-bad.yaml
run <<'CMD'
kubectl apply --dry-run=server -f class-bad.yaml
CMD
run <<'CMD'
cat class.yaml
kubectl apply -f class.yaml
CMD
cat > template.yaml <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: one-gpu
  namespace: $NS
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: $CLASS
YAML
# One Pod spec, written with different claims. The restricted fields and the
# own ServiceAccount from the authoring spec are in every copy.
pod() { # name, claim entries (YAML list for spec.resourceClaims), container claim names
  local name=$1 claims=$2; shift 2
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $name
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
YAML
  local c
  for c in "$@"; do
    local cname=${c%%:*} claim=${c#*:}
    cat <<YAML
    - name: $cname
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
          - name: $claim
      volumeMounts:
        - name: tmp
          mountPath: /tmp
YAML
  done
  cat <<YAML
  volumes:
    - name: tmp
      emptyDir: {}
  resourceClaims:
$claims
YAML
}
cat > workload-ns.yaml <<YAML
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
pod gpu-pod '    - name: gpu
      resourceClaimTemplateName: one-gpu' app:gpu > pod.yaml
run <<'CMD'
cat workload-ns.yaml
kubectl apply -f workload-ns.yaml
CMD
run <<'CMD'
cat template.yaml
kubectl apply -f template.yaml
CMD
run <<'CMD'
cat pod.yaml
kubectl apply -f pod.yaml
CMD
run <<'CMD'
kubectl wait pod/gpu-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get pod gpu-pod -n "$NS"
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS"
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS" -o json | jq '.items[0] | {name: .metadata.name, ownedBy: (.metadata.ownerReferences[0] | .kind + "/" + .name), reservedFor: [.status.reservedFor[] | .resource + "/" + .name], allocated: [.status.allocation.devices.results[] | {request, driver, pool, device}]}'
CMD
run <<'CMD'
kubectl get pod gpu-pod -n "$NS" -o jsonpath='{.status.resourceClaimStatuses}{"\n"}'
CMD
run <<'CMD'
kubectl logs gpu-pod -n "$NS" -c app
CMD

echo '## step 6e: two containers share one claim'
pod shared-pod '    - name: gpu
      resourceClaimTemplateName: one-gpu' first:gpu second:gpu > shared.yaml
run <<'CMD'
kubectl apply -f shared.yaml
kubectl wait pod/shared-pod -n "$NS" --for=condition=Ready --timeout=120s
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | "\(.metadata.name)  pod \(.metadata.ownerReferences[0].name)  device \(.status.allocation.devices.results[0].device)  consumers \(.status.reservedFor | length)"'
CMD
run <<'CMD'
for c in first second; do echo "-- container $c"; kubectl logs shared-pod -n "$NS" -c "$c"; done
CMD
run <<'CMD'
diff <(kubectl logs shared-pod -n "$NS" -c first) <(kubectl logs shared-pod -n "$NS" -c second) && echo "both containers see the same device"
CMD

echo '## step 6f: a claim that cannot be allocated stays pending'
cat > impossible.yaml <<YAML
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
                  expression: device.capacity['$DRIVER'].memory.compareTo(quantity('100Gi')) >= 0
YAML
pod huge-pod '    - name: gpu
      resourceClaimTemplateName: huge-gpu' app:gpu > huge.yaml
run <<'CMD'
cat impossible.yaml
kubectl apply -f impossible.yaml -f huge.yaml
CMD
run <<'CMD'
kubectl wait pod/huge-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod huge-pod -n "$NS"
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS"
CMD
until_output 60 kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o name
run <<'CMD'
kubectl get events -n "$NS" --field-selector involvedObject.name=huge-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "huge-pod") | "claim \(.metadata.name): allocation \(.status.allocation // "none")"'
CMD
run <<'CMD'
kubectl delete pod huge-pod -n "$NS" --wait=true
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
CMD

# The other cause of the same event: a claim whose selectors match, but every
# matching device is already held by another claim. A claim for all the free
# devices uses them up, then one more claim finds none.
held_list() { kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | .metadata.name as $c | .status.allocation.devices.results[]? | "\(.device) held by \($c)"' | sort; }
free_list() { comm -23 <(kubectl get resourceslices -o json | jq -r '.items[].spec.devices[].name' | sort) <(kubectl get resourceclaim -A -o json | jq -r '.items[].status.allocation.devices.results[]?.device' | sort); }
export -f held_list free_list
run <<'CMD'
held_list
echo "free:" $(free_list)
CMD
free=$(free_list | wc -l | tr -d ' ')
cat > exhaust.yaml <<YAML
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata:
  name: rest-of-the-gpus
  namespace: $NS
spec:
  spec:
    devices:
      requests:
        - name: gpus
          exactly:
            deviceClassName: $CLASS
            count: $free
YAML
pod hog-pod '    - name: gpus
      resourceClaimTemplateName: rest-of-the-gpus' app:gpus > hog.yaml
run <<'CMD'
cat exhaust.yaml
kubectl apply -f exhaust.yaml -f hog.yaml
kubectl wait pod/hog-pod -n "$NS" --for=condition=Ready --timeout=120s
CMD
run <<'CMD'
held_list
echo "free:" $(free_list)
CMD
pod late-pod '    - name: gpu
      resourceClaimTemplateName: one-gpu' app:gpu > late.yaml
run <<'CMD'
kubectl apply -f late.yaml
kubectl wait pod/late-pod -n "$NS" --for=condition=PodScheduled=False --timeout=120s
kubectl get pod late-pod -n "$NS"
CMD
until_output 60 kubectl get events -n "$NS" --field-selector involvedObject.name=late-pod,reason=FailedScheduling -o name
run <<'CMD'
kubectl get events -n "$NS" --field-selector involvedObject.name=late-pod,reason=FailedScheduling -o custom-columns='REASON:.reason,MESSAGE:.message'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "late-pod") | "claim \(.metadata.name): allocation \(.status.allocation // "none")"'
CMD
run <<'CMD'
kubectl delete pod hog-pod -n "$NS" --wait=true
kubectl wait pod/late-pod -n "$NS" --for=condition=Ready --timeout=120s
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "late-pod") | "claim \(.metadata.name): device \(.status.allocation.devices.results[0].device)"'
CMD
run <<'CMD'
kubectl delete pod late-pod -n "$NS" --wait=true
kubectl get resourceclaim -n "$NS" --no-headers | awk '{print $1, $2}'
CMD

echo '## step 6g: the same device through an extended resource name'
run <<'CMD'
kubectl get nodes -o json | jq -c '.items[0].status.allocatable | keys'
CMD
cat > extended.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: extended-pod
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
      command: ["sh", "-c", "env | grep -E '^(GPU_|DRA_)' | sort; trap 'exit 0' TERM; sleep 3600 & wait"]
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
          example.com/gpu: "1"
      volumeMounts:
        - name: tmp
          mountPath: /tmp
  volumes:
    - name: tmp
      emptyDir: {}
YAML
run <<'CMD'
cat extended.yaml
kubectl apply -f extended.yaml
kubectl wait pod/extended-pod -n "$NS" --for=condition=Ready --timeout=120s
CMD
run <<'CMD'
kubectl get resourceclaim -n "$NS" -o json | jq -r '.items[] | select(.metadata.ownerReferences[0].name == "extended-pod") | "claim for extended-pod: class \(.spec.devices.requests[0].exactly.deviceClassName) count \(.spec.devices.requests[0].exactly.count) device \(.status.allocation.devices.results[0].device)"'
CMD
run <<'CMD'
kubectl get pod extended-pod -n "$NS" -o json | jq -c '.status.extendedResourceClaimStatus'
CMD
run <<'CMD'
kubectl logs extended-pod -n "$NS"
CMD

echo '## step 6h: tear down what the lab created'
run <<'CMD'
kubectl delete namespace "$NS" --wait=true
CMD
run <<'CMD'
helm uninstall dra-example-driver -n "$NS_DRIVER" --wait
kubectl delete namespace "$NS_DRIVER" --wait=true
kubectl delete deviceclass "$CLASS"
CMD
until_gone() { local i; for i in $(seq 1 120); do [ -z "$(kubectl get resourceslices --field-selector spec.driver=$DRIVER -o name 2>/dev/null)" ] && return 0; sleep 1; done; echo "timed out after 120s waiting for the driver's ResourceSlices to go"; return 1; }
until_gone
cleaned=1
run <<'CMD'
kubectl get resourceslices,deviceclass,resourceclaims -A
CMD
cd / && rm -rf "$work"
echo '## done'
exit 0
