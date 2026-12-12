#!/usr/bin/env bash
# Lab 00.06, extension: server-side apply in depth. Tier A (kind).
#
# What it shows, on one Deployment, one HorizontalPodAutoscaler and one custom
# resource, in eight steps (the numbers are the script's "## step N" lines):
# steps 1 and 2, a managedFields entry read field by field; step 3, the move
# from client-side apply (the last-applied annotation) to server-side apply;
# step 4, two field managers in conflict, the error text, and the three ways
# out: --force-conflicts, a matching value (shared ownership) and dropping the
# field; step 5, list types: the merge key of a built-in list (containers,
# env) and a custom resource with an atomic, a set and a map list, two
# managers each; step 6, who owns spec.replicas after kubectl scale and after
# a HorizontalPodAutoscaler writes it, the conflict that follows, and what
# happens to a field when its owner drops it before the HPA has written;
# step 7, --dry-run=server and kubectl diff --server-side, which report a
# conflict or a change and store nothing; step 8, the footprint and the
# cleanup.
#
# Run this ONLY against a kind cluster you own (or were given), from the
# repository root, with the context of that cluster current. It checks that the
# context starts with kind-. Nothing here reaches a cloud account.
#
# What it creates. Namespace p00-06-ssa, labelled restricted, with one
# ServiceAccount and the Deployment web (the section 1 baseline: non-root, a
# read-only root file system, every capability dropped, RuntimeDefault seccomp,
# no ServiceAccount token, requests and a memory limit, the image pinned by
# digest). One HorizontalPodAutoscaler. One CustomResourceDefinition,
# widgets.lab.p00-06.example, which has no controller. The HPA needs no
# metrics-server here: it enforces minReplicas before it reads any metric.
# Everything is deleted at the end.
#
# The cluster. When the lab runs under the harness, etcd runs with
# unsafe-no-fsync (the lab cluster is disposable and the host's disk is slow).
# Never set that on a cluster whose data you need.
#
# Tools. The script uses kubectl and jq from the machine and records their
# versions. No tool is downloaded, so there is nothing to check a hash against.
#
# The steps that fail on purpose are labelled "deliberate".
set +e

# Read commands from stdin, one per line, print each exactly as it runs, then run it.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }

BUSYBOX='busybox@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec' # busybox:1.37
export BUSYBOX

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
# Remote-engine guard: the footprint at the end calls docker, which must be local to this machine.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for res in ns/p00-06-ssa crd/widgets.lab.p00-06.example; do
  if kubectl get "$res" >/dev/null 2>&1; then
    echo "refusing to run: $res exists and the cleanup would delete it" >&2; exit 2
  fi
done
work=$(mktemp -d)
cleaned=0
cleanup() {
  [ "$cleaned" = 1 ] && return
  cleaned=1
  cd / || true
  kubectl delete ns p00-06-ssa --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
  kubectl delete crd widgets.lab.p00-06.example --ignore-not-found --timeout=60s >/dev/null 2>&1
}
trap 'cleanup; rm -rf "$work"' EXIT
cd "$work" || exit 2

# Poll a command until it prints the wanted text, for at most $3 seconds.
until_out() { local want=$1 cmd=$2 max=${3:-90} i=0; while [ $i -lt "$max" ]; do [ "$(eval "$cmd" 2>/dev/null)" = "$want" ] && return 0; sleep 2; i=$((i+2)); done; return 1; }

# The manifest Git would hold. A function writes it so that one step can change
# the replica count, or leave the field out, with no second copy of the file.
manifest() { # $1 = replicas line (empty to leave the field out), $2 = minReadySeconds
  cat > web.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
  labels:
    app: web
spec:
${1:+  $1}
  minReadySeconds: ${2:-5}
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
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
        - name: web
          image: $BUSYBOX  # busybox:1.37
          command: ["sleep", "3600"]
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
YAML
}

echo '## step 1: a Deployment created by client-side apply'
each <<'CMD'
kubectl version --client | head -1
jq --version
kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}{"\n"}'
CMD
each <<'CMD'
kubectl create namespace p00-06-ssa
kubectl label namespace p00-06-ssa pod-security.kubernetes.io/enforce=restricted
kubectl create serviceaccount web-sa -n p00-06-ssa
CMD
manifest "replicas: 1" 5
each <<'CMD'
cat web.yaml
CMD
each <<'CMD'
kubectl apply -f web.yaml
kubectl rollout status deploy/web -n p00-06-ssa --timeout=120s
CMD

echo '## step 2: read managedFields'
each <<'CMD'
owners() { kubectl get "$1" -n p00-06-ssa -o json --show-managed-fields | jq -r '.metadata.managedFields[] | "\(.manager) \(.operation)\(if .subresource then " (" + .subresource + ")" else "" end)"' | sort; }
owns() { kubectl get "$1" -n p00-06-ssa -o json --show-managed-fields | jq -r --arg re "$2" '.metadata.managedFields[] | "\(.manager) \(.operation)\(if .subresource then " (" + .subresource + ")" else "" end)" as $who | (.fieldsV1 | [paths(. == {}) | select(last != ".") | map(sub("^f:"; "")) | join(".")] | .[] | select(test($re))) | "\($who) | \(.)"' | sort; }
CMD
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o json --show-managed-fields | jq '.metadata.managedFields | length, (.[0] | del(.fieldsV1))'
CMD
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o json --show-managed-fields | jq -c '.metadata.managedFields[0].fieldsV1["f:spec"] | keys, (.["f:template"]["f:spec"]["f:containers"] | keys)'
CMD
each <<'CMD'
owns deploy/web 'replicas|minReadySeconds|image$'
CMD
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o json | jq -r '.metadata.annotations | keys[]'
CMD

echo '## step 3: from client-side apply to server-side apply'
each <<'CMD'
kubectl apply --server-side -f web.yaml
owners deploy/web
owns deploy/web 'replicas|minReadySeconds'
CMD
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o json | jq -r '.metadata.annotations | keys[]'
CMD

echo '## step 4: two managers, one field'
echo '# Deliberate failure: team-b applies minReadySeconds: 30, which kubectl owns with the value 5. Expect a conflict.'
cat > team-b.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  minReadySeconds: 30
YAML
each <<'CMD'
cat team-b.yaml
kubectl apply --server-side --field-manager=team-b -f team-b.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
CMD
echo '# Way out 1: --force-conflicts. The value changes and the field leaves the other manager.'
each <<'CMD'
kubectl apply --server-side --field-manager=team-b --force-conflicts -f team-b.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
owns deploy/web 'minReadySeconds'
CMD
echo '# Deliberate failure: kubectl applies its file again, which still says 5. The conflict is now with team-b.'
each <<'CMD'
kubectl apply --server-side -f web.yaml
CMD
echo '# Way out 2: the file takes the live value, so the two managers share the field.'
manifest "replicas: 1" 30
each <<'CMD'
kubectl apply --server-side -f web.yaml
owns deploy/web 'minReadySeconds'
CMD
echo '# Way out 3: team-b gives up its claim by applying without the field. The value stays.'
cat > team-b-empty.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
YAML
each <<'CMD'
cat team-b-empty.yaml
kubectl apply --server-side --field-manager=team-b -f team-b-empty.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
owns deploy/web 'minReadySeconds'
CMD

echo '## step 5: list types and merge keys'
each <<'CMD'
kubectl get --raw /openapi/v3/apis/apps/v1 | jq -r '.components.schemas["io.k8s.api.core.v1.Container"].properties | to_entries[] | select(.key | IN("env","ports","args","command","volumeMounts")) | "\(.key): \(.value["x-kubernetes-list-type"]) \(.value["x-kubernetes-list-map-keys"] // [] | join(","))"'
CMD
cat > team-b-env.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  template:
    spec:
      containers:
        - name: web
          env:
            - name: LOG_LEVEL
              value: debug
YAML
each <<'CMD'
cat team-b-env.yaml
kubectl apply --server-side --field-manager=team-b -f team-b-env.yaml
kubectl rollout status deploy/web -n p00-06-ssa --timeout=120s
owns deploy/web 'containers[.]k:[{]"name":"web"[}][.](env|name|image)'
CMD
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}{.spec.template.spec.containers[0].env}{"\n"}'
CMD
cat > widgets-crd.yaml <<'YAML'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: widgets.lab.p00-06.example
spec:
  group: lab.p00-06.example
  scope: Namespaced
  names: {plural: widgets, singular: widget, kind: Widget}
  versions:
    - name: v1
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                atomicList:
                  type: array
                  x-kubernetes-list-type: atomic
                  items: {type: string}
                setList:
                  type: array
                  x-kubernetes-list-type: set
                  items: {type: string}
                mapList:
                  type: array
                  x-kubernetes-list-type: map
                  x-kubernetes-list-map-keys: [name]
                  items:
                    type: object
                    required: [name]
                    properties:
                      name: {type: string}
                      size: {type: integer}
YAML
cat > widget-a.yaml <<'YAML'
apiVersion: lab.p00-06.example/v1
kind: Widget
metadata: {name: w, namespace: p00-06-ssa}
spec:
  atomicList: [a1, a2]
  setList: [s1]
  mapList: [{name: n1, size: 1}]
YAML
cat > widget-b.yaml <<'YAML'
apiVersion: lab.p00-06.example/v1
kind: Widget
metadata: {name: w, namespace: p00-06-ssa}
spec:
  atomicList: [b1]
  setList: [s2]
  mapList: [{name: n2, size: 2}]
YAML
each <<'CMD'
kubectl apply -f widgets-crd.yaml
kubectl wait --for=condition=Established crd/widgets.lab.p00-06.example --timeout=60s
kubectl apply --server-side --field-manager=team-a -f widget-a.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
CMD
echo '# Deliberate failure: team-b sends its own atomic list. Only one manager owns an atomic list.'
each <<'CMD'
kubectl apply --server-side --field-manager=team-b -f widget-b.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
CMD
echo '# The failed apply stored nothing. Forced, it replaces the atomic list as a whole and merges the set and map lists entry by entry.'
each <<'CMD'
kubectl apply --server-side --field-manager=team-b --force-conflicts -f widget-b.yaml
kubectl get widget w -n p00-06-ssa -o json | jq -c .spec
owns widget.lab.p00-06.example/w 'List'
CMD

echo '## step 6: who owns spec.replicas'
each <<'CMD'
kubectl scale deploy web -n p00-06-ssa --replicas=3
owners deploy/web
owns deploy/web 'replicas'
CMD
manifest "replicas: 2" 30
echo '# Deliberate failure: the file says 2 and kubectl scale set 3. Expect a conflict with the scale entry.'
each <<'CMD'
kubectl apply --server-side -f web.yaml
CMD
each <<'CMD'
kubectl apply --server-side --force-conflicts -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
CMD
echo '# The file loses its replicas line while kubectl still owns the field and no HPA has written it: the field is reset to its default, 1.'
manifest "" 30
each <<'CMD'
kubectl apply --server-side -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
CMD
cat > hpa.yaml <<'YAML'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: web
  namespace: p00-06-ssa
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  minReplicas: 2
  maxReplicas: 3
  metrics:
    - type: Resource
      resource: {name: cpu, target: {type: Utilization, averageUtilization: 80}}
YAML
echo '# A HorizontalPodAutoscaler with minReplicas 2 now writes the field, while no manager owns it.'
each <<'CMD'
kubectl apply -f hpa.yaml
CMD
until_out 2 "kubectl get deploy web -n p00-06-ssa -o jsonpath='{.spec.replicas}'" 90
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
CMD
echo '# The file says replicas: 1. Nobody owns the field, so there is no conflict and the apply wins, until the HPA writes again.'
manifest "replicas: 1" 30
each <<'CMD'
kubectl apply --server-side -f web.yaml
CMD
until_out 2 "kubectl get deploy web -n p00-06-ssa -o jsonpath='{.spec.replicas}'" 90
each <<'CMD'
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
CMD
echo '# Deliberate failure: Git still says replicas: 1 and the HPA wrote 2. Now the HPA owns the field: expect a conflict with kube-controller-manager.'
each <<'CMD'
kubectl apply --server-side -f web.yaml
CMD
echo '# The way out is to take the line out of the file. The HPA keeps the field and the value.'
manifest "" 30
each <<'CMD'
kubectl apply --server-side -f web.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='replicas={.spec.replicas}{"\n"}'
owns deploy/web 'replicas'
CMD

echo '## step 7: dry runs and diffs against the server'
each <<'CMD'
kubectl apply --server-side --dry-run=server -f web.yaml
CMD
echo '# Deliberate failure, stored nowhere: a server dry run by a third manager reports the conflict a real apply would.'
sed 's/minReadySeconds: 30/minReadySeconds: 60/' team-b.yaml > team-c.yaml
each <<'CMD'
kubectl apply --server-side --dry-run=server --field-manager=team-c -f team-c.yaml
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
CMD
manifest "" 45
each <<'CMD'
kubectl diff --server-side -f web.yaml > diff.out; echo "exit status: $?"
grep -E '^[+-] +minReadySeconds' diff.out
kubectl get deploy web -n p00-06-ssa -o jsonpath='minReadySeconds={.spec.minReadySeconds}{"\n"}'
CMD
manifest "" 30
each <<'CMD'
kubectl diff --server-side -f web.yaml; echo "exit status: $?"
CMD

echo '## step 8: the footprint, then clean up'
each <<'CMD'
docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(docker ps -q --filter label=io.x-k8s.kind.cluster)
cat /proc/pressure/memory
CMD
cleanup
each <<'CMD'
kubectl get ns p00-06-ssa 2>&1 | tail -1
kubectl get crd widgets.lab.p00-06.example 2>&1 | tail -1
CMD
echo '## done'
