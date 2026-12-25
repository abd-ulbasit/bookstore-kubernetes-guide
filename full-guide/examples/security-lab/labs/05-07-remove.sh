#!/usr/bin/env bash
# Lab 05.07, step 17i: the removal block of the chapter's "Removing an engine"
# section, and its four counts, run as the page prints them. Tier A (kind).
#
# Run this ONLY against a kind cluster you own, as the workflow
# lab-on-runner.yml does with cluster=kind (script=05-07-remove). It refuses
# any kubectl context that is not kind-*, and a cluster that already has a
# kyverno namespace or one of the five other namespaces the block deletes.
# LAB_CONTEXT, when set, must equal the current context.
#
# It installs the Kyverno that step 17a installs, makes the namespaces the
# chapter's commands name (open, kyverno-demo, signed, policy, generated) and
# four policies under the chapter's names, two of which put Pods and
# Namespaces on Kyverno's webhooks. Then it reads the two blocks out of the
# chapter and runs them line by line, so what ran is what the page says.
# Needs kubectl, helm, awk and sha256sum, and internet access for the chart
# and the images.
set +e

LAB_CONTEXT=${LAB_CONTEXT:-}
KYVERNO_CHART=3.9.2
KYVERNO_CHART_SHA256=f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
# registry.k8s.io/pause:3.10.1. Its user is 65535 and it needs no writable path.
PAUSE='registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c'
NAMESPACES="open kyverno-demo signed policy generated"
CHAPTER="$(cd "$(dirname "$0")/../../.." && pwd)/05-security/07-admission-control-and-policy-as-code.md"

redact() { sed -e "s|$work|work|g" -e "s|$HOME|~|g"; }
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$(printf "%s\n" "$cmd" | redact)"; eval "$cmd" 2>&1 | redact; echo; }
fail() { echo "FAILED: $*"; exit 1; }
export KUBECTL_REQUEST_TIMEOUT=60s

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if [ -n "$LAB_CONTEXT" ] && [ "$ctx" != "$LAB_CONTEXT" ]; then
  echo "refusing to run: the kubectl context is not LAB_CONTEXT" >&2; exit 2
fi
for n in kyverno $NAMESPACES; do
  kubectl get namespace "$n" >/dev/null 2>&1 && { echo "refusing to run: a $n namespace exists, and this lab deletes it" >&2; exit 2; }
done
[ -f "$CHAPTER" ] || { echo "the chapter is not there: $CHAPTER" >&2; exit 2; }

# The first ```sh block of the chapter whose first line starts with $1.
block() {
  awk -v want="$1" '
    /^```sh$/ { inside = 1; first = 1; take = 0; next }
    /^```/    { if (take) exit; inside = 0; next }
    inside && first { first = 0; take = (index($0, want) == 1) }
    inside && take  { print }' "$CHAPTER"
}
removal=$(block 'kubectl delete clusterpolicy --all')
counts=$(block "kubectl get crd -o name | grep -cE 'kyverno")
[ -n "$removal" ] && [ "$(printf '%s\n' "$counts" | wc -l | tr -d ' ')" = 4 ] || { echo "the chapter's two blocks were not found" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 2
# The cluster is a throwaway kind cluster; on a failure it is left for reading.
trap 'cd / && rm -rf "$work"' EXIT

echo '## step 17i: the removal block of the chapter, run as printed'
run <<'CMD'
uname -sr
kubectl version --client | head -1
helm version --short
CMD

echo '# Setup: the Kyverno of step 17a, the namespaces and four policies.'
echo
helm repo add kyverno https://kyverno.github.io/kyverno/ --force-update >/dev/null || fail "no chart repository"
helm pull kyverno/kyverno --version "$KYVERNO_CHART" --destination . >/dev/null || fail "the chart did not download"
echo "$KYVERNO_CHART_SHA256  kyverno-$KYVERNO_CHART.tgz" | sha256sum -c - || fail "the chart digest is not the published one"
kubectl create namespace kyverno >/dev/null || fail "namespace kyverno"
kubectl label namespace kyverno pod-security.kubernetes.io/enforce=restricted >/dev/null
helm install kyverno "kyverno-$KYVERNO_CHART.tgz" --namespace kyverno --set admissionController.replicas=1 --set reportsController.replicas=1 --set cleanupController.enabled=false --set features.generateValidatingAdmissionPolicy.enabled=false --set features.validatingAdmissionPolicyReports.enabled=false --set-string 'admissionController.dnsConfig.options[0].name=ndots' --set-string 'admissionController.dnsConfig.options[0].value=1' >/dev/null || fail "the install failed"
for _ in $(seq 1 60); do kubectl -n kyverno wait --for=condition=Available deploy --all --timeout=10s >/dev/null 2>&1 && break; sleep 5; done
kubectl -n kyverno wait --for=condition=Available deploy --all --timeout=10s >/dev/null || fail "Kyverno was not available in time"

cat > policies.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: default-data-class
spec:
  rules:
    - name: add-data-classification
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["policy"]
      mutate:
        patchStrategicMerge:
          metadata:
            labels:
              +(data-classification): internal
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: default-deny
spec:
  rules:
    - name: default-deny
      match:
        any:
          - resources:
              kinds: ["Namespace"]
      exclude:
        any:
          - resources:
              namespaces: ["kube-system", "kube-public", "kube-node-lease", "local-path-storage", "default", "kyverno"]
      generate:
        apiVersion: networking.k8s.io/v1
        kind: NetworkPolicy
        name: default-deny
        namespace: "{{request.object.metadata.name}}"
        synchronize: true
        data:
          spec:
            podSelector: {}
            policyTypes: ["Ingress", "Egress"]
---
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: allowed-registries
spec:
  background: false
  rules:
    - name: allowed-registries
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["policy"]
      validate:
        failureAction: Enforce
        message: "BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
        pattern:
          spec:
            containers:
              - image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
---
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: allowed-registries-cel
spec:
  validationActions: [Deny]
  matchConstraints:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: policy
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  validations:
    - expression: "object.spec.containers.all(c, c.image.startsWith('registry.k8s.io/') || c.image.startsWith('ghcr.io/abd-ulbasit/'))"
      message: "BK-LAB-002: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
YAML
# The webhooks can lag the Deployments: a server dry run of the policies
# passes once they answer.
for _ in $(seq 1 60); do kubectl apply --dry-run=server -f policies.yaml >/dev/null 2>&1 && break; sleep 3; done
kubectl apply -f policies.yaml || fail "the policies were not created"
kubectl wait --for=condition=Ready clusterpolicy --all --timeout=120s >/dev/null || fail "the policies were not Ready"
sleep 10
for n in $NAMESPACES; do
  cat <<YAML | kubectl apply -f - >/dev/null || fail "namespace $n"
apiVersion: v1
kind: Namespace
metadata:
  name: $n
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
done
cat > pod.yaml <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: allowed
  namespace: policy
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsNonRoot: true
    runAsUser: 65535
    runAsGroup: 65535
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $PAUSE
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 32Mi}
YAML
for _ in $(seq 1 30); do kubectl -n policy get serviceaccount default >/dev/null 2>&1 && break; sleep 1; done
kubectl apply -f pod.yaml >/dev/null || fail "the Pod was not admitted"
kubectl -n policy wait --for=condition=Ready pod/allowed --timeout=120s >/dev/null || fail "the Pod is not Ready"
for _ in $(seq 1 30); do kubectl -n generated get networkpolicy default-deny >/dev/null 2>&1 && break; sleep 2; done

echo
echo '# What there is to remove.'
echo
run <<'CMD'
kubectl get clusterpolicy,validatingpolicy -o name | sort
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{" "}{.rules[*].resources}{"\n"}{end}'
kubectl -n generated get networkpolicy -o name
CMD
echo '# The four counts before the removal.'
echo
while IFS= read -r line; do printf '$ %s\n' "$line"; eval "$line" 2>&1; done <<< "$counts"
echo

echo "# The chapter's removal block, one line at a time."
echo
bad=0
while IFS= read -r line; do
  printf '$ %s\n' "$line"
  eval "$line" </dev/null 2>&1 | redact
  rc=${PIPESTATUS[0]}
  [ "$rc" = 0 ] || { echo "# exit $rc"; bad=1; }
  echo
done <<< "$removal"

echo "# The chapter's four counts. Each listing is checked first, because a failed"
echo "# kubectl also counts 0."
echo
for kind in crd validatingwebhookconfigurations,mutatingwebhookconfigurations clusterrole,clusterrolebinding namespace; do
  kubectl get "$kind" -o name >/dev/null || fail "could not list $kind"
done
while IFS= read -r line; do
  printf '$ %s\n' "$line"
  n=$(eval "$line" 2>&1)
  echo "$n"
  [ "$n" = 0 ] || bad=1
  echo
done <<< "$counts"
[ "$bad" = 0 ] || fail "a line of the block failed, or something of Kyverno remains"
echo "the block removed Kyverno: every line exited 0 and the four counts are 0"
