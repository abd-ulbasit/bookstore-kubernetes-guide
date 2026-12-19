#!/usr/bin/env bash
# Lab 11.10, adoption steps 7m to 7s. Tier A (kind).
#
# What it shows. The golden-path adoption ratio, computed from Kyverno policy
# reports, and what the ratio is made of.
#   1  Kyverno at a pinned chart version, with the admission controller and the
#      reports controller only.
#   2  Three tenant namespaces and nine Deployments, written to look like what
#      teams really have: some started from the platform's template, some
#      copied the label and dropped the rest, some never used it.
#   3  Two ValidatingPolicy objects in Audit mode. Nothing is refused. One asks
#      "does the Deployment claim the road" (a label). The other asks "does it
#      meet the road's contract" (its own ServiceAccount, no token mounted, a
#      read-only root filesystem, a memory limit).
#   4  The PolicyReports, joined with jq into one table, and the ratio per
#      team and overall. The label alone and the contract give different
#      numbers.
#   5  One team fixes one Deployment, and the ratio moves.
#   6  The footprint of the lab, then clean up.
# The DORA numbers of steps 7a to 7l come from the other recording of this
# chapter (labs/11-10-dora.sh); this script does not compute them.
#
# What it creates. Four namespaces on a kind cluster you own, each labelled
# restricted before anything runs in it: p11-10-kyverno (Kyverno) and
# p11-10-team-a, p11-10-team-b and p11-10-team-c (the tenants, each with a
# default-deny NetworkPolicy, one ServiceAccount and three Deployments of the
# pause image). It also creates Kyverno's cluster-wide parts: CRDs,
# ClusterRoles, ClusterRoleBindings, webhook configurations and two
# ValidatingPolicy objects, which cannot be namespaced. It refuses to start
# when the cluster already has Kyverno CRDs, Kyverno webhooks, Kyverno
# ClusterRoles or a namespace that starts with p11-10, checks that the
# kubectl context starts with kind-, and removes everything it made. Nothing
# reaches a cloud account. The only outbound traffic is the pull of the
# pinned chart and images.
#
# Four of the nine Deployments are deliberately off the baseline of
# docs/security-first-authoring.md section 1: they keep the default
# ServiceAccount, mount its token, have a writable root filesystem and no
# memory limit, because a team that has not adopted the road looks like that.
# They still pass Pod Security restricted, which is the point: the namespace
# label does not tell the platform who is on the road. The steps that create
# them are labelled "deliberate". The pause image runs no code of its own.
#
# kubectl, Helm, jq and awk come from the machine, and so does Docker for the
# footprint step. The Helm chart is checked against the digest its repository
# publishes and against the pinned one; third-party images are pinned by
# digest.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
FAILS=0
check() { local d=$1; if eval "$2" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; }

NS_KY=p11-10-kyverno
TEAMS="p11-10-team-a p11-10-team-b p11-10-team-c"
KYVERNO_CHART=3.9.2
KYVERNO_SHA=f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
PAUSE_IMAGE='registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c' # pause:3.10.1
PAUSE_UID=65535

for t in kubectl helm jq awk docker curl sha256sum; do
  command -v "$t" >/dev/null 2>&1 || { echo "missing tool: $t" >&2; exit 2; }
done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
found=$( { kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports\.io'
           kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno
           kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno
           kubectl get ns -o name 2>/dev/null | grep p11-10; } | head -5)
if [ -n "$found" ]; then
  echo "refusing to run: this cluster already has Kyverno or p11-10 objects:" >&2
  echo "$found" >&2
  exit 2
fi

work=$(mktemp -d) && cd "$work" || exit 1
export work
ours=0
cleanup() {
  if [ "$ours" = 1 ]; then
    kubectl delete validatingpolicy p11-10-road-label p11-10-road-contract --ignore-not-found --wait=false >/dev/null 2>&1
    helm uninstall kyverno -n "$NS_KY" --wait --timeout 3m >/dev/null 2>&1
    kubectl delete ns "$NS_KY" $TEAMS --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports\.io' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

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
  # Fail closed: a tarball that did not pass both checks must not stay behind
  # for the helm install on the next line to pick up.
  rm -f "$f"
  echo "chart_fetch: $f did not pass its digest checks; removed, not installing" >&2
  return 1
}

# The reports of every Deployment in the tenant namespaces, as one JSON file.
reports() { kubectl get policyreports.wgpolicyk8s.io -A -o json > reports.json 2>/dev/null; }
# How many (Deployment, policy) results the two road policies have written.
nresults() {
  reports
  jq '[.items[] | select(.scope.kind == "Deployment") | .results[]? | select(.policy | startswith("p11-10-road-")) | select(.result == "pass" or .result == "fail")] | length' reports.json 2>/dev/null || echo 0
}
# Wait up to 5 minutes until the two policies have a result for every Deployment.
wait_results() {
  local want=$1 i n=0
  for i in $(seq 1 100); do
    n=$(nresults)
    [ "$n" = "$want" ] && break
    sleep 3
  done
  echo "results written by the two policies: $n of $want"
}
# result_of NAMESPACE DEPLOYMENT POLICY: pass, fail or none.
result_of() {
  jq -r --arg ns "$1" --arg n "$2" --arg p "$3" '[.items[] | select(.metadata.namespace == $ns and .scope.kind == "Deployment" and .scope.name == $n) | .results[]? | select(.policy == $p) | .result] | first // "none"' reports.json
}

#############################################################################
echo '## step 7m: Kyverno at a pinned chart, in a restricted namespace, with the admission and reports controllers only'
cat > kyverno-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-kyverno
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
# Image digests are those of the v1.19.2 tags, read from the registry on
# 2026-12-18. The background and cleanup controllers are off: ValidatingPolicy
# is evaluated by the admission and reports controllers.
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
ours=1
run <<CMD
kubectl apply -f kyverno-ns.yaml
chart_fetch https://kyverno.github.io/kyverno/ kyverno $KYVERNO_CHART $KYVERNO_SHA
helm upgrade --install kyverno ./kyverno-$KYVERNO_CHART.tgz --namespace $NS_KY -f kyverno-values.yaml --wait --timeout 8m 2>&1 | grep -E '^(NAME|STATUS|REVISION)'
kubectl -n $NS_KY get deploy
CMD
# Silent gate: chart_fetch ran inside the block above under set +e and deleted
# the chart when it failed a digest check. Stop the lab rather than go on
# without Kyverno; the exit trap removes what the block created.
[ -f "kyverno-$KYVERNO_CHART.tgz" ] || { echo "the Kyverno chart did not pass its digest checks; stopping" >&2; exit 1; }
check 'the admission and reports controllers are available' '[ "$(kubectl -n p11-10-kyverno get deploy -o json | jq "[.items[] | select(.status.availableReplicas == 1)] | length")" = 2 ]'
run <<'CMD'
kubectl get crd -o name | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports\.io' | sed 's#customresourcedefinition.apiextensions.k8s.io/##' | sort
CMD

#############################################################################
echo '## step 7n: three tenant namespaces, restricted, and nine Deployments in them; four are deliberate, off the road'
cat > tenants.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-team-a
  labels:
    platform.example/tenant: "true"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-team-b
  labels:
    platform.example/tenant: "true"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p11-10-team-c
  labels:
    platform.example/tenant: "true"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
# One ServiceAccount (no token mounted) and a default-deny NetworkPolicy per team.
for ns in $TEAMS; do
  cat >> tenants.yaml <<YAML
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: app
  namespace: $ns
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
YAML
done
# dep NAMESPACE NAME LABEL CONTRACT: the Deployment as a team might have it.
#   LABEL yes     carries platform.example/golden-path: bookstore-service
#   CONTRACT yes  its own ServiceAccount, no token mounted, a read-only root
#                 filesystem and a memory limit (the baseline of section 1)
#   CONTRACT no   the default ServiceAccount and its token, a writable root
#                 filesystem, no limit (still admitted by restricted)
dep() {
  local ns=$1 name=$2 lab=$3 con=$4
  echo '---'
  printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: %s\n  namespace: %s\n' "$name" "$ns"
  [ "$lab" = yes ] && printf '  labels:\n    platform.example/golden-path: bookstore-service\n'
  printf 'spec:\n  replicas: 1\n  selector:\n    matchLabels:\n      app: %s\n  template:\n    metadata:\n      labels:\n        app: %s\n    spec:\n' "$name" "$name"
  if [ "$con" = yes ]; then
    printf '      serviceAccountName: app\n      automountServiceAccountToken: false\n'
  fi
  printf '      securityContext:\n        runAsNonRoot: true\n        runAsUser: %s\n        runAsGroup: %s\n        seccompProfile:\n          type: RuntimeDefault\n' "$PAUSE_UID" "$PAUSE_UID"
  printf '      containers:\n        - name: app\n          image: %s\n          securityContext:\n            allowPrivilegeEscalation: false\n            readOnlyRootFilesystem: %s\n            capabilities:\n              drop: ["ALL"]\n' "$PAUSE_IMAGE" "$([ "$con" = yes ] && echo true || echo false)"
  if [ "$con" = yes ]; then
    printf '          resources:\n            requests: { cpu: 10m, memory: 8Mi }\n            limits: { memory: 16Mi }\n'
  fi
  printf '          volumeMounts:\n            - name: tmp\n              mountPath: /tmp\n      volumes:\n        - name: tmp\n          emptyDir: {}\n'
}
# team-a: all three started from the template
{ dep p11-10-team-a catalog yes yes; dep p11-10-team-a orders yes yes; dep p11-10-team-a search yes yes
# team-b: one on the road, one that copied the label and dropped the rest (deliberate), one that meets the contract without the label
  dep p11-10-team-b payments yes yes; dep p11-10-team-b reviews yes no; dep p11-10-team-b recommend no yes
# team-c: two never used the template (deliberate), and one that copied the label and dropped the rest (deliberate)
  dep p11-10-team-c mailer no no; dep p11-10-team-c exports yes no; dep p11-10-team-c legacy-sync no no
} > deployments.yaml
run <<'CMD'
kubectl apply -f tenants.yaml
kubectl apply -f deployments.yaml
for ns in p11-10-team-a p11-10-team-b p11-10-team-c; do kubectl -n "$ns" rollout status deploy --timeout=180s 2>&1 | tail -n 3; done
kubectl get deploy -A -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.readyReplicas,LABEL:.metadata.labels.platform\.example/golden-path' | grep -E 'NAMESPACE|p11-10-team'
CMD
check 'nine Deployments are ready' '[ "$(kubectl get deploy -A -o json | jq "[.items[] | select(.metadata.namespace | startswith(\"p11-10-team-\")) | select(.status.readyReplicas == 1)] | length")" = 9 ]'
echo '(the pause image runs no code; only the fields on the Deployments differ)'

#############################################################################
echo '## step 7o: the road as two ValidatingPolicy objects in Audit mode; nobody is refused'
cat > policies.yaml <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: p11-10-road-label
spec:
  validationActions: [Audit]
  evaluation:
    background:
      enabled: true
  matchConstraints:
    namespaceSelector:
      matchLabels:
        platform.example/tenant: "true"
    resourceRules:
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["deployments"]
  validations:
    - expression: "has(object.metadata.labels) && 'platform.example/golden-path' in object.metadata.labels && object.metadata.labels['platform.example/golden-path'] == 'bookstore-service'"
      message: "the Deployment does not claim the golden path (label platform.example/golden-path)"
---
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: p11-10-road-contract
spec:
  validationActions: [Audit]
  evaluation:
    background:
      enabled: true
  matchConstraints:
    namespaceSelector:
      matchLabels:
        platform.example/tenant: "true"
    resourceRules:
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["deployments"]
  validations:
    - expression: "has(object.spec.template.spec.serviceAccountName) && object.spec.template.spec.serviceAccountName != 'default'"
      message: "the Pod template must use its own ServiceAccount, not default"
    - expression: "has(object.spec.template.spec.automountServiceAccountToken) && object.spec.template.spec.automountServiceAccountToken == false"
      message: "the Pod template must set automountServiceAccountToken: false"
    - expression: "object.spec.template.spec.containers.all(c, has(c.securityContext) && has(c.securityContext.readOnlyRootFilesystem) && c.securityContext.readOnlyRootFilesystem == true)"
      message: "every container must set readOnlyRootFilesystem: true"
    - expression: "object.spec.template.spec.containers.all(c, has(c.resources) && has(c.resources.limits) && 'memory' in c.resources.limits)"
      message: "every container must set a memory limit"
YAML
run <<'CMD'
kubectl apply -f policies.yaml
kubectl get validatingpolicy
CMD
run <<'CMD'
wait_results 18
CMD
# Audit refuses nothing: a new off-road Deployment is admitted (server dry run, so nothing is kept).
echo '(deliberate: this Deployment is off the road, and Audit admits it; a server dry run, so nothing is kept)'
run <<'CMD'
dep p11-10-team-c scratch no no | kubectl apply --dry-run=server -f -
CMD
run <<'CMD'
kubectl get policyreports.wgpolicyk8s.io -A -o custom-columns='NAMESPACE:.metadata.namespace,SCOPE:.scope.name,PASS:.summary.pass,FAIL:.summary.fail,WARN:.summary.warn,ERROR:.summary.error' | grep -E 'NAMESPACE|p11-10-team'
CMD
run <<'CMD'
jq -r '.items[] | select(.scope.kind == "Deployment" and .metadata.namespace == "p11-10-team-b" and .scope.name == "reviews") | .results[] | "\(.policy) \(.result): \(.message)"' reports.json
CMD

#############################################################################
echo '## step 7p: the adoption ratio, joined from the reports'
cat > adoption.jq <<'JQ'
# One row per Deployment: its team, its name, and the result of each policy.
[.items[]
 | select(.scope.kind == "Deployment" and (.metadata.namespace | startswith("p11-10-team-")))
 | {team: (.metadata.namespace | sub("p11-10-team-"; "")),
    name: .scope.name,
    label: ([.results[]? | select(.policy == "p11-10-road-label") | .result] | first // "none"),
    contract: ([.results[]? | select(.policy == "p11-10-road-contract") | .result] | first // "none")}]
| sort_by(.team, .name)
JQ
cat > ratio.sh <<'SH'
# ratio.sh: the table and the ratios, from reports.json
jq -f adoption.jq reports.json > rows.json
printf '%-6s %-12s %-10s %s\n' team deployment label contract
jq -r '.[] | [.team, .name, .label, .contract] | @tsv' rows.json |
  awk -F'\t' '{printf "%-6s %-12s %-10s %s\n", $1, $2, $3, $4}'
echo
jq -r '.[] | [.team, (.label == "pass"), (.contract == "pass")] | @tsv' rows.json |
  awk -F'\t' '
    {n[$1]++; l[$1] += ($2 == "true"); c[$1] += ($3 == "true"); r[$1] += ($2 == "true" && $3 == "true")
     N++; L += ($2 == "true"); C += ($3 == "true"); R += ($2 == "true" && $3 == "true")}
    END {
      printf "%-8s %-12s %-12s %-12s %s\n", "team", "deployments", "label", "contract", "on the road"
      split("a b c", order, " ")
      for (i = 1; i <= 3; i++) { t = order[i]; printf "%-8s %-12d %-12d %-12d %d (%.0f%%)\n", t, n[t], l[t], c[t], r[t], 100 * r[t] / n[t] }
      printf "%-8s %-12d %-12d %-12d %d (%.1f%%)\n", "all", N, L, C, R, 100 * R / N
      printf "\nadoption: %d of %d Deployments are on the road = %.1f%%\n", R, N, 100 * R / N
      printf "by label alone it would read: %d of %d = %.1f%%\n", L, N, 100 * L / N
    }'
SH
run <<'CMD'
cat adoption.jq
CMD
run <<'CMD'
bash ratio.sh
CMD
check 'the ratio is 4 of 9 on the road, 6 of 9 by label alone' 'bash ratio.sh | grep -q "adoption: 4 of 9" && bash ratio.sh | grep -q "label alone it would read: 6 of 9"'

#############################################################################
echo '## step 7q: a team adopts, and the ratio moves'
# team-c brings exports onto the road: its own ServiceAccount, no token, a
# read-only root filesystem and a memory limit. Same label, same image.
dep p11-10-team-c exports yes yes > exports-on-road.yaml
show_exports() { kubectl -n p11-10-team-c get deploy exports -o json | jq -c '.spec.template.spec | {serviceAccountName, automountServiceAccountToken, readOnlyRootFilesystem: .containers[0].securityContext.readOnlyRootFilesystem, limits: .containers[0].resources.limits}'; }
run <<'CMD'
show_exports
kubectl apply -f exports-on-road.yaml
kubectl -n p11-10-team-c rollout status deploy/exports --timeout=180s
show_exports
CMD
for i in $(seq 1 100); do reports; [ "$(result_of p11-10-team-c exports p11-10-road-contract)" = pass ] && break; sleep 3; done
run <<'CMD'
bash ratio.sh
CMD
check 'the ratio is now 5 of 9 on the road' 'bash ratio.sh | grep -q "adoption: 5 of 9"'
echo '(Kyverno keeps the latest result of each Deployment, not a series: a trend needs this table saved on a schedule)'

#############################################################################
echo '## step 7r: what Kyverno and the tenants cost in memory'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
docker exec "$NODE" crictl stats -o json | jq -r '[.stats[] | {ns: (.attributes.labels["io.kubernetes.pod.namespace"] // ""), c: .attributes.metadata.name, b: ((.memory.workingSetBytes.value // "0") | tonumber)}] | map(select(.ns | startswith("p11-10-"))) | group_by(.ns + "/" + .c) | .[] | "\(.[0].ns)/\(.[0].c): \(map(.b) | add | . / 1048576 | floor) MiB working set"'
kubectl -n p11-10-kyverno get pods -o json | jq -r '.items[] | .metadata.name as $n | .spec.containers[] | "\($n) limit \(.resources.limits.memory // "none")"'
cat /proc/pressure/memory
CMD

#############################################################################
echo '## step 7s: clean up what the lab created'
run <<'CMD'
kubectl delete validatingpolicy p11-10-road-label p11-10-road-contract --wait=true --timeout=2m
helm uninstall kyverno -n p11-10-kyverno --wait --timeout 3m
kubectl delete ns p11-10-kyverno p11-10-team-a p11-10-team-b p11-10-team-c --wait=true --timeout=3m
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found
kubectl get crd -o name | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports\.io' | xargs -r kubectl delete --wait=true --timeout=2m
kubectl get clusterrole,clusterrolebinding -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found > /dev/null
CMD
run <<'CMD'
echo "p11-10 namespaces left: $(kubectl get ns -o name | grep -c p11-10)"
echo "Kyverno and policy-report CRDs left: $(kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io|openreports\.io')"
echo "Kyverno webhook configurations left: $(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ci kyverno)"
echo "Kyverno ClusterRoles left: $(kubectl get clusterrole -o name | grep -ci kyverno)"
CMD
ours=0

if [ "$FAILS" = 0 ]; then
  echo '## lab complete: every check passed'
else
  echo "## lab complete: $FAILS check(s) failed"
fi
[ "$FAILS" = 0 ]
