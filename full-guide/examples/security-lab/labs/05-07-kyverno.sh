#!/usr/bin/env bash
# Lab 05.07, Kyverno steps 17a to 17h: a registry allow-list, a mutate rule, a
# generate rule, and the break-glass path for an engine that is down. Tier A
# (kind).
#
# Run this ONLY against a kind cluster you own, as the workflow
# lab-on-runner.yml does with cluster=kind (script=05-07-kyverno), or by hand
# on a kind cluster that has no Kyverno. It refuses any kubectl context that is
# not kind-*, and refuses a cluster that already has a kyverno namespace, so it
# never removes an engine it did not install. LAB_CONTEXT, when set, must equal
# the current context. Its output is appended to the chapter's transcript as
# steps 17a to 17h.
#
# What it shows, on one Kyverno install (chart 3.9.2, the pin the chapter's
# own full mode uses, with the background controller switched on because a
# generate rule needs it; the chart's own images are pinned by tag, not by
# digest, and the lab Pods are pinned by digest):
#   17a  the chart's published SHA-256 checked, then Kyverno installed
#   17b  a ClusterPolicy that admits images only from named registries: one
#        Pod refused, one admitted
#   17c  a mutate rule that adds a default label only when it is absent
#   17d  a generate rule that gives each new namespace a default-deny
#        NetworkPolicy, kept in sync
#   17e  the engine down while its webhooks stay, with failurePolicy Fail,
#        then the documented recovery: delete the two resource webhook
#        configurations, fix the cause, and read that Kyverno recreated them
#   17f  a scale to zero, which Kyverno answers by removing its own webhooks
#   17g  the allow-list again as a ValidatingPolicy, the CEL type that
#        replaces ClusterPolicy (deprecated in 1.19; the 1.19 docs planned
#        removal in 1.20)
#   17h  Kyverno removed, with nothing of it left
#
# It creates the namespaces kyverno, p05-07-policy and p05-07-generated, three
# ClusterPolicies, and Pods that run the pause image. Every
# namespace is labelled restricted and every Pod carries the baseline. The
# refused Pod names a busybox image on docker.io. It is refused before any
# pull, and the two times a step lets it in, it is deleted at once. All of it
# is removed at the end, or by the exit trap. The images come
# from registry.k8s.io, docker.io and the Kyverno chart's own registries, and
# the chart from kyverno.github.io, so the cluster needs internet access.
# Needs kubectl, helm, jq, curl and sha256sum.
set +e

LAB_CONTEXT=${LAB_CONTEXT:-}
NS=p05-07-policy
GEN=p05-07-generated
KYVERNO_CHART=3.9.2
# The digest of kyverno-3.9.2.tgz, as the chart repository's index.yaml
# publishes it.
KYVERNO_CHART_SHA256=f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e
# registry.k8s.io/pause:3.10.1, the multi-architecture index digest. The image
# declares user 65535:65535 and runs /pause, so it needs no writable path and
# stays up without a shell.
PAUSE='registry.k8s.io/pause@sha256:278fb9dbcca9518083ad1e11276933a2e96f23de604a3a08cc3c80002767d24c'
# busybox:1.36 on docker.io, the digest the chapter already uses. docker.io is
# not on the allow-list.
BUSYBOX='busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662'

redact() { sed -e "s|$work|work|g" -e "s|$HOME|~|g"; }
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$(printf "%s\n" "$cmd" | redact)"; eval "$cmd" 2>&1 | redact; echo; }
fail() { echo "FAILED: $*"; exit 1; }

# kubectl with a deadline, so a webhook that never answers cannot hang the lab.
export KUBECTL_REQUEST_TIMEOUT=60s

ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if [ -n "$LAB_CONTEXT" ] && [ "$ctx" != "$LAB_CONTEXT" ]; then
  echo "refusing to run: the kubectl context is not LAB_CONTEXT" >&2; exit 2
fi
if kubectl get namespace kyverno >/dev/null 2>&1; then
  echo "refusing to run: a kyverno namespace exists, and this lab removes what it installs" >&2; exit 2
fi
work=$(mktemp -d) && cd "$work" || exit 2
removed=no

# What Kyverno leaves behind, one object per line.
engine_left() {
  kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io'
  kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno
  kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno
  kubectl get namespace -o name 2>/dev/null | grep -E 'namespace/(kyverno|p05-07-)'
}

cleanup() {
  rc=$?
  if [ "$removed" != yes ]; then
    echo '## cleanup'
    for pass in 1 2 3; do
      # An engine that is down with failurePolicy Fail refuses every request
      # its webhooks match, including these deletes. Bring it back, and
      # delete the resource webhook configurations, as the break-glass step
      # does, before anything else.
      kubectl -n kyverno patch deploy kyverno-admission-controller --type merge -p '{"spec":{"template":{"spec":{"nodeSelector":null}}}}' >/dev/null 2>&1
      kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=1 >/dev/null 2>&1
      kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs kubectl delete --ignore-not-found >/dev/null 2>&1
      kubectl delete clusterpolicy,validatingpolicy --all --ignore-not-found >/dev/null 2>&1
      kubectl -n "$NS" delete pods --all --force --grace-period=0 --ignore-not-found >/dev/null 2>&1
      kubectl delete namespace "$NS" "$GEN" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1
      helm uninstall kyverno --namespace kyverno --no-hooks --wait --timeout 3m >/dev/null 2>&1
      kubectl delete namespace kyverno --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1
      kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs kubectl delete --ignore-not-found >/dev/null 2>&1
      kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io' | xargs kubectl delete --wait=true --timeout=120s >/dev/null 2>&1
      kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno | xargs kubectl delete --ignore-not-found >/dev/null 2>&1
      left=$(engine_left)
      [ -z "$left" ] && break
      sleep 10
    done
    if [ -n "$left" ]; then echo "STILL PRESENT, remove by hand:"; echo "$left"; else echo "nothing of Kyverno remains"; fi
  fi
  cd / && rm -rf "$work"
}
trap cleanup EXIT

# Wait until every Deployment in the kyverno namespace is Available.
wait_deploys() {
  for i in $(seq 1 60); do
    kubectl -n kyverno wait --for=condition=Available deploy --all --timeout=10s >/dev/null 2>&1 && return 0
    sleep 5
  done
  return 1
}

# A Pod with the baseline from the guide's section 1: its own ServiceAccount
# with no token, restricted-level securityContext, a read-only root with a
# writable /tmp, resources, and a digest-pinned image. Arguments: name,
# namespace, image, uid, then optional extra labels, each as "key: value".
pod_yaml() {
  local name=$1 ns=$2 image=$3 uid=$4 cmdline=; shift 4
  # The pause image runs /pause on its own. busybox needs a command.
  [ "$image" = "$BUSYBOX" ] && cmdline=$'      command: ["/bin/sleep", "3600"]\n'
  echo "apiVersion: v1"
  echo "kind: Pod"
  echo "metadata:"
  echo "  name: $name"
  echo "  namespace: $ns"
  if [ "$#" -gt 0 ]; then echo "  labels:"; for l in "$@"; do echo "    $l"; done; fi
  cat <<YAML
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  securityContext:
    runAsNonRoot: true
    runAsUser: $uid
    runAsGroup: $uid
    seccompProfile:
      type: RuntimeDefault
  containers:
    - name: app
      image: $image
${cmdline}      securityContext:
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

# The allow-list refuses refused.yaml: a server dry run is refused the same way as the real request and stores nothing.
refused_now() { kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -qE "blocked|BK-LAB-00[12]"; }

echo '## step 17a: Kyverno, installed from a chart whose published digest was checked'
run <<'CMD'
kubectl config current-context
kubectl version --client | head -1
helm version --short
CMD
run <<CMD
helm repo add kyverno https://kyverno.github.io/kyverno/ --force-update
helm pull kyverno/kyverno --version $KYVERNO_CHART --destination .
echo "$KYVERNO_CHART_SHA256  kyverno-$KYVERNO_CHART.tgz" | sha256sum -c -
CMD
[ -f "kyverno-$KYVERNO_CHART.tgz" ] || fail "the chart did not download"
echo "$KYVERNO_CHART_SHA256  kyverno-$KYVERNO_CHART.tgz" | sha256sum -c - >/dev/null 2>&1 || fail "the chart digest is not the published one"
run <<'CMD'
kubectl create namespace kyverno
kubectl label namespace kyverno pod-security.kubernetes.io/enforce=restricted
CMD
# The values of the chapter's own full mode, with one change: the background
# controller stays on, because it serves generate rules. The cleanup controller
# stays off, and so do the generated ValidatingAdmissionPolicies and their
# reports.
run <<CMD
helm install kyverno kyverno-$KYVERNO_CHART.tgz --namespace kyverno --set admissionController.replicas=1 --set reportsController.replicas=1 --set cleanupController.enabled=false --set features.generateValidatingAdmissionPolicy.enabled=false --set features.validatingAdmissionPolicyReports.enabled=false --set-string 'admissionController.dnsConfig.options[0].name=ndots' --set-string 'admissionController.dnsConfig.options[0].value=1' | head -n 4
CMD
wait_deploys || fail "the Kyverno Deployments were not available in time"
run <<'CMD'
kubectl -n kyverno get deploy
kubectl -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep kyverno | sort
CMD

kubectl create namespace "$NS" >/dev/null 2>&1
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null 2>&1
kubectl -n "$NS" create serviceaccount app >/dev/null 2>&1
pod_yaml allowed "$NS" "$PAUSE" 65535 > allowed.yaml
pod_yaml refused "$NS" "$BUSYBOX" 65534 > refused.yaml

echo '## step 17b: an allow-list of registries: one Pod refused, one admitted'
cat > policy-allowed-registries.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p05-07-allowed-registries
spec:
  background: false
  rules:
    - name: allowed-registries
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p05-07-policy"]
      preconditions:
        any:
          - key: "{{request.operation}}"
            operator: NotEquals
            value: DELETE
      validate:
        failureAction: Enforce
        message: "BK-LAB-001: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
        foreach:
          - list: "request.object.spec.initContainers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
          - list: "request.object.spec.containers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
          - list: "request.object.spec.ephemeralContainers"
            pattern:
              image: "registry.k8s.io/* | ghcr.io/abd-ulbasit/*"
YAML
# Deployments Available does not mean the webhooks answer: the Service rules can lag the Pod by a few seconds, and a policy create calls a webhook.
for i in $(seq 1 60); do kubectl apply --dry-run=server -f policy-allowed-registries.yaml >/dev/null 2>&1 && break; sleep 3; done
run <<'CMD'
cat policy-allowed-registries.yaml
CMD
run <<'CMD'
kubectl apply -f policy-allowed-registries.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready clusterpolicy/p05-07-allowed-registries --timeout=120s
CMD
# The webhook carries the rule once its configuration is rewritten.
for i in $(seq 1 30); do kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q 'blocked' && break; sleep 2; done
refused_now || fail "17b: the allow-list did not refuse the Pod"
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD
run <<'CMD'
kubectl apply -f allowed.yaml
CMD
run <<'CMD'
kubectl -n p05-07-policy wait --for=condition=Ready pod/allowed --timeout=120s
CMD
run <<'CMD'
kubectl -n p05-07-policy get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.containers[0].image}{"\n"}{end}'
CMD

kubectl -n "$NS" get pod allowed >/dev/null 2>&1 || fail "17b: the allowed Pod was not admitted"
echo '## step 17c: a mutate rule: a default label, added only when it is absent'
cat > policy-default-label.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p05-07-default-data-class
spec:
  rules:
    - name: add-data-classification
      match:
        any:
          - resources:
              kinds: ["Pod"]
              namespaces: ["p05-07-policy"]
      mutate:
        patchStrategicMerge:
          metadata:
            labels:
              +(data-classification): internal
YAML
pod_yaml plain "$NS" "$PAUSE" 65535 > plain.yaml
pod_yaml explicit "$NS" "$PAUSE" 65535 'data-classification: public' > explicit.yaml
run <<'CMD'
cat policy-default-label.yaml
CMD
run <<'CMD'
kubectl apply -f policy-default-label.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready clusterpolicy/p05-07-default-data-class --timeout=120s
CMD
echo '# The label is in the manifest of the second Pod and not of the first.'
echo
run <<'CMD'
grep -c data-classification plain.yaml explicit.yaml
CMD
for i in $(seq 1 30); do kubectl get mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg -o jsonpath='{.webhooks[*].name}' 2>/dev/null | grep -q mutate && break; sleep 2; done
sleep 5
run <<'CMD'
kubectl apply -f plain.yaml
kubectl apply -f explicit.yaml
CMD
run <<'CMD'
kubectl -n p05-07-policy wait --for=condition=Ready pod/plain pod/explicit --timeout=120s >/dev/null; kubectl -n p05-07-policy get pods -L data-classification
CMD
[ "$(kubectl -n "$NS" get pod plain -o json | jq -r '.metadata.labels["data-classification"]')" = internal ] || fail "17c: the default label was not added"
[ "$(kubectl -n "$NS" get pod explicit -o json | jq -r '.metadata.labels["data-classification"]')" = public ] || fail "17c: the explicit label was overwritten"

echo '## step 17d: a generate rule: a default-deny NetworkPolicy in each new namespace'
cat > policy-default-deny.yaml <<'YAML'
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: p05-07-default-deny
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
YAML
cat > generated-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p05-07-generated
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
YAML
# The background controller creates the generated object, so its ServiceAccount
# needs the right to create it. Read what the chart grants.
run <<'CMD'
kubectl auth can-i --list --as=system:serviceaccount:kyverno:kyverno-background-controller | grep -E '^Resources|networkpolicies'
CMD
run <<'CMD'
cat policy-default-deny.yaml
CMD
run <<'CMD'
kubectl apply -f policy-default-deny.yaml
CMD
run <<'CMD'
kubectl wait --for=condition=Ready clusterpolicy/p05-07-default-deny --timeout=120s
CMD
sleep 5
run <<'CMD'
kubectl apply -f generated-ns.yaml
CMD
for i in $(seq 1 30); do kubectl -n "$GEN" get networkpolicy default-deny >/dev/null 2>&1 && break; sleep 2; done
run <<'CMD'
kubectl -n p05-07-generated get networkpolicy default-deny -o jsonpath='{.metadata.name} podSelector={.spec.podSelector} policyTypes={.spec.policyTypes} managed-by={.metadata.labels.app\.kubernetes\.io/managed-by}{"\n"}'
CMD
echo '# A namespace that existed before the policy was not touched.'
echo
run <<'CMD'
kubectl -n p05-07-policy get networkpolicy
CMD
UID1=$(kubectl -n "$GEN" get networkpolicy default-deny -o jsonpath='{.metadata.uid}' 2>/dev/null)
echo '$ kubectl -n p05-07-generated delete networkpolicy default-deny'
kubectl -n "$GEN" delete networkpolicy default-deny 2>&1
for i in $(seq 1 30); do
  UID2=$(kubectl -n "$GEN" get networkpolicy default-deny -o jsonpath='{.metadata.uid}' 2>/dev/null)
  [ -n "$UID2" ] && [ "$UID2" != "$UID1" ] && break
  sleep 2
done
if [ -n "$UID2" ] && [ "$UID2" != "$UID1" ]; then echo "recreated by Kyverno: a new object (the UID changed)"; else echo "NOT recreated"; fi
[ -n "$UID2" ] && [ "$UID2" != "$UID1" ] || fail "17d: the NetworkPolicy was not recreated"
echo
run <<'CMD'
kubectl -n p05-07-generated get networkpolicy
CMD

# The admission controller's webhook lines, one webhook per line.
HOOKS_V="kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{\" failurePolicy=\"}{.failurePolicy}{\" timeoutSeconds=\"}{.timeoutSeconds}{\"\\n\"}{end}'"
HOOKS_M="kubectl get mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{\" failurePolicy=\"}{.failurePolicy}{\" timeoutSeconds=\"}{.timeoutSeconds}{\"\\n\"}{end}'"
ADM_POD="kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller"
cat > down-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p05-07-down
  labels:
    pod-security.kubernetes.io/enforce: restricted
YAML
pod_yaml allowed-down "$NS" "$PAUSE" 65535 > allowed-down.yaml

echo '## step 17e: break-glass: an engine that is down while its webhooks stay, with failurePolicy Fail'
echo '# The two resource webhook configurations, before anything is wrong.'
echo
show() { printf '$ %s\n' "$*" | redact; eval "$*" 2>&1 | redact; echo; }
show "$HOOKS_V"
show "$HOOKS_M"
STRATEGY=$(kubectl -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.strategy}')
echo '# Take the admission controller down the way an outage does: its one Pod'
echo '# is gone, the Deployment still asks for one, and nothing can start it.'
echo '# The Recreate strategy stops the old Pod first, and a node selector that'
echo '# no node carries leaves the new one Pending.'
echo
run <<'CMD'
kubectl -n kyverno patch deploy kyverno-admission-controller --type merge -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null},"template":{"spec":{"nodeSelector":{"p05-07-wedge":"none"}}}}}'
CMD
for i in $(seq 1 60); do
  [ -z "$(kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller --field-selector=status.phase=Running -o name 2>/dev/null)" ] && \
  [ -n "$(kubectl -n kyverno get pods -l app.kubernetes.io/component=admission-controller -o name 2>/dev/null)" ] && break
  sleep 3
done
kubectl apply --dry-run=server -f allowed-down.yaml >/dev/null 2>&1 && fail "17e: the request was admitted with the engine down"
show "$ADM_POD"
echo '# The webhook configurations are still there. Every request they match now fails.'
echo
show "$HOOKS_V"
run <<'CMD'
kubectl apply -f allowed-down.yaml; echo "apply exit=$?"
CMD
run <<'CMD'
kubectl apply -f down-ns.yaml; echo "apply exit=$?"
CMD
run <<'CMD'
kubectl -n p05-07-policy delete pod allowed; echo "delete exit=$?"
CMD
echo '# The documented recovery, from the Kyverno troubleshooting guide, "API server is'
echo '# blocked": delete the two resource webhook configurations. The other Kyverno'
echo '# webhooks are for internal operations.'
echo
run <<'CMD'
kubectl delete validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg
CMD
run <<'CMD'
kubectl delete mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg
CMD
run <<'CMD'
kubectl apply -f allowed-down.yaml; echo "apply exit=$?"
CMD
echo '# Nothing enforces the allow-list while the webhooks are gone: the Pod that the'
echo '# policy refuses in step 17b is admitted now.'
echo
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD
kubectl -n "$NS" get pod refused >/dev/null 2>&1 || fail "17e: with the webhooks deleted the Pod was not admitted"
sleep 10
echo '# No controller is running, so nothing recreates the configurations yet.'
echo
run <<'CMD'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -c resource
CMD
run <<'CMD'
kubectl -n p05-07-policy delete pod refused allowed-down --force --grace-period=0
CMD
echo '# Fix the cause: the node selector, and the strategy the chart had.'
echo
run <<CMD
kubectl -n kyverno patch deploy kyverno-admission-controller --type merge -p '{"spec":{"strategy":$STRATEGY,"template":{"spec":{"nodeSelector":null}}}}'
CMD
run <<'CMD'
kubectl -n kyverno wait --for=condition=Available deploy/kyverno-admission-controller --timeout=180s
CMD
echo
for i in $(seq 1 60); do
  kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg >/dev/null 2>&1 && kubectl get mutatingwebhookconfiguration kyverno-resource-mutating-webhook-cfg >/dev/null 2>&1 && break
  sleep 3
done
echo '# Kyverno recreated both from the policies that are installed.'
echo
show "$HOOKS_V"
show "$HOOKS_M"
for i in $(seq 1 40); do kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q 'blocked' && break; sleep 3; done
refused_now || fail "17e: the allow-list does not refuse the Pod after the recovery"
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD

echo '## step 17f: a scale to zero, which Kyverno answers by removing its own webhooks'
echo '# Kyverno 1.19.2 deletes the webhook configurations it manages when its'
echo '# admission controller Deployment is scaled to zero replicas (pkg/webhooks/'
echo '# server.go, cleanup). That is the difference from step 17e: the engine is'
echo '# gone on purpose, so admission is open and not refused.'
echo
run <<'CMD'
kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=0
CMD
for i in $(seq 1 40); do
  [ "$(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -c resource)" = 0 ] && break
  sleep 3
done
run <<'CMD'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -c resource
CMD
[ "$(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -c resource)" = 0 ] || fail "17f: the resource webhook configurations are still there at zero replicas"
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD
kubectl -n "$NS" get pod refused >/dev/null 2>&1 || fail "17f: with the Deployment at zero the Pod was not admitted"
run <<'CMD'
kubectl -n p05-07-policy delete pod refused --force --grace-period=0
CMD
run <<'CMD'
kubectl -n kyverno scale deploy kyverno-admission-controller --replicas=1
CMD
kubectl -n kyverno wait --for=condition=Available deploy/kyverno-admission-controller --timeout=180s >/dev/null 2>&1
for i in $(seq 1 60); do
  [ "$(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -c resource)" = 2 ] && break
  sleep 3
done
run <<'CMD'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep resource
CMD
for i in $(seq 1 40); do kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q 'blocked' && break; sleep 3; done
refused_now || fail "17f: the allow-list does not refuse the Pod after the scale up"
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD

echo '## step 17g: the same allow-list as a ValidatingPolicy, the CEL type that replaces ClusterPolicy'
cat > vpol-allowed-registries.yaml <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: p05-07-allowed-registries-cel
spec:
  validationActions: [Deny]
  matchConstraints:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: p05-07-policy
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  variables:
    - name: containers
      expression: "object.spec.containers + object.spec.?initContainers.orValue([]) + object.spec.?ephemeralContainers.orValue([])"
  validations:
    - expression: "variables.containers.all(c, c.image.startsWith('registry.k8s.io/') || c.image.startsWith('ghcr.io/abd-ulbasit/'))"
      message: "BK-LAB-002: images must come from registry.k8s.io or ghcr.io/abd-ulbasit"
YAML
run <<'CMD'
cat vpol-allowed-registries.yaml
CMD
run <<'CMD'
kubectl delete clusterpolicy p05-07-allowed-registries
CMD
run <<'CMD'
kubectl apply -f vpol-allowed-registries.yaml
CMD
for i in $(seq 1 40); do kubectl apply --dry-run=server -f refused.yaml 2>&1 | grep -q 'BK-LAB-002' && break; sleep 3; done
refused_now || fail "17g: the ValidatingPolicy did not refuse the Pod"
run <<'CMD'
kubectl get validatingpolicies
CMD
run <<'CMD'
kubectl apply -f refused.yaml; echo "apply exit=$?"
CMD
# A fresh compliant Pod, so the rule has a request to admit; "allowed" exists.
pod_yaml allowed-cel "$NS" "$PAUSE" 65535 > allowed-cel.yaml
run <<'CMD'
kubectl apply -f allowed.yaml
kubectl apply -f allowed-cel.yaml
CMD
run <<'CMD'
kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{range .webhooks[*]}{.name}{"\n"}{end}'
CMD

echo '## step 17h: remove Kyverno, its CRDs, its webhook configurations and the lab objects'
run <<'CMD'
kubectl delete clusterpolicy p05-07-default-data-class p05-07-default-deny
kubectl delete validatingpolicy p05-07-allowed-registries-cel
kubectl delete namespace p05-07-policy p05-07-generated --wait=true
helm uninstall kyverno --namespace kyverno --no-hooks --wait --timeout 3m
kubectl delete namespace kyverno --wait=true
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found
kubectl get crd -o name | grep -E 'kyverno\.io|wgpolicyk8s\.io' | xargs -r kubectl delete --wait=true
kubectl get clusterrole,clusterrolebinding -o name | grep -i kyverno | xargs -r kubectl delete --ignore-not-found
CMD
run <<'CMD'
kubectl get crd -o name | grep -cE 'kyverno\.io|wgpolicyk8s\.io'
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name | grep -ci kyverno
kubectl get clusterrole,clusterrolebinding -o name | grep -ci kyverno
kubectl get namespace -o name | grep -cE 'namespace/(kyverno|p05-07-)'
CMD
left=$(engine_left)
if [ -z "$left" ]; then removed=yes; else echo "left behind: $left"; fi
echo '## done'
