#!/usr/bin/env bash
# Chapter 18.02: the DevSecOps lifecycle and operating model. Tier A (kind).
#
# A guardrail first, then a gate, with Kyverno. One rule: every container image
# is pinned by digest. The lab rolls it out in the order a platform team would:
#
#   Part 1 (no cluster)  downloads the Kyverno CLI v1.20.0 and checks it against
#                        the SHA-256 the release publishes, then runs the policy
#                        on two manifests the way a pull request would.
#   Part 2 (kind)        installs the Kyverno chart 3.10.0 (checked against the
#                        digest its repository publishes, every image pinned by
#                        digest), applies the policy as a ValidatingPolicy that
#                        warns and records (the guardrail), reads what it found
#                        on a workload that was already running, lets the team
#                        fix it, then switches the same policy to Deny (the gate).
#   Part 3 (kind)        who may override the gate: what a team identity can and
#                        cannot do, an exception approved by a platform identity,
#                        a check for an exception whose date has passed, and the
#                        revoke.
#   Part 4 (kind)        defence in depth on one threat: a pod in one team's
#                        namespace reaches a service in another. Pod Security and
#                        the Kyverno gate both admit it, so a NetworkPolicy has to
#                        stop it.
#
# Run this ONLY against a kind cluster you own. The kubectl context must start
# with kind-; the script refuses any other. It creates four namespaces named
# p18-02-*, each labelled restricted, one Helm release and the cluster-scoped
# objects that the Kyverno chart and the lab's policy add, and it removes all of
# them at the end. It refuses to start if Kyverno is already on the cluster.
#
# Downloads: the Kyverno CLI and the chart come from the project's GitHub
# release and chart repository, and the images from the registries that the
# chart and the manifests name (reg.kyverno.io, ghcr.io and Docker Hub). Nothing
# here reaches a cloud account, and no payload runs: the workloads are busybox
# Pods that sleep or serve one static line. The "intruder" is a sleeping Pod
# that makes one HTTP request inside the cluster.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

KYVERNO=v1.20.0
CHART=3.10.0
# The digest the chart repository publishes for kyverno-3.10.0.tgz (index.yaml).
CHART_SHA256=55961392dc0821eb367323f0e9585c061dd4407ef7ada921bd56ea1642c2a301
# The SHA-256 of the release's checksums.txt (the asset digest GitHub shows).
CHECKSUMS_SHA256=b33755669f3337ff7d172f45382b55f0a96f39c87cf66c7f18274ef5cc414292
# Kyverno images, tag v1.20.0, by digest.
D_KYVERNO=sha256:9de49c5416ea536f00a205527197ac048abdf32c5a75d633cd9afff8928f359d
D_KYVERNOPRE=sha256:339067e083430e0c97007541bef9cfdbac89bee13f7228772c77ae8aead14b8b
D_REPORTS=sha256:f54e3cc106fadb1a615d0ec11c42f741f51d3580a5f70dfbe7bd7ec58864ef03
D_CLI=sha256:bd2b8b7c9d550ecf04e0bacaf351adce2f82ce67fd3f291075edcee7f8ab4ab4
D_READINESS=sha256:6079a30d75fe7ba868a5a7e5dfa71ee92a3a8bae97adcea1c8cfb1009280ee6c
# busybox:1.36, the digest chapter 05.07 pins.
BUSYBOX=busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
POLICY=require-image-digest
VPOL=validatingpolicies.policies.kyverno.io
POLEX=policyexceptions.policies.kyverno.io
DEPLOYER=system:serviceaccount:p18-02-team-b:team-deployer
APPROVER=system:serviceaccount:p18-02-exceptions:approver
NAMESPACES="p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b"

# verify FILE EXPECTED: print OK, or stop the lab if the SHA-256 differs.
verify() {
  local got
  got=$( (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1)
  if [ "$got" = "$2" ]; then echo "$1: OK"; else echo "$1: SHA-256 MISMATCH, expected $2 got $got" >&2; exit 2; fi
}

for tool in curl jq helm tar; do
  command -v "$tool" >/dev/null 2>&1 || { echo "needs $tool on the PATH" >&2; exit 2; }
done

work=$(mktemp -d) && cd "$work" || exit 1
have_cluster=0
cleanup() {
  if [ "$have_cluster" = 1 ]; then
    kubectl delete "$VPOL" "$POLICY" --ignore-not-found >/dev/null 2>&1
    kubectl -n p18-02-exceptions delete "$POLEX" --all --ignore-not-found >/dev/null 2>&1
    kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
    helm uninstall kyverno --namespace p18-02-kyverno --no-hooks >/dev/null 2>&1
    kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
    kubectl delete ns $NAMESPACES --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
    kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

# The Pod Security labels every p18-02 namespace carries, at the same version.
psa_labels() {
  cat <<LABELS
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/audit-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
LABELS
}

echo '## part 1: the policy, and the Kyverno CLI downloaded and checked'

# ---- the manifests every part uses ------------------------------------------

cat >policy.yaml <<'YAML'
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: require-image-digest
  annotations:
    policies.kyverno.io/title: Require an image digest
    policies.kyverno.io/description: Every container image names a digest, so a tag cannot be repointed after review.
spec:
  evaluation:
    mode: Kubernetes
  # The guardrail: tell the client, and record the result in a policy report.
  # Nothing is refused.
  validationActions: [Warn, Audit]
  matchConstraints:
    # Only the lab's team namespaces. A policy that reaches every namespace
    # would also judge the cluster's own Pods.
    namespaceSelector:
      matchLabels:
        security.example/guardrail: p18-02
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  validations:
    - expression: "object.spec.containers.all(c, c.image.matches('@sha256:[a-f0-9]{64}$'))"
      message: "every container image must be pinned by digest (name@sha256:...)"
YAML

cat >team-a.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: workload
  namespace: p18-02-team-a
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger
  namespace: p18-02-team-a
  labels:
    app.kubernetes.io/name: ledger
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: ledger
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ledger
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX # busybox:1.36
          command: ["sh", "-c", "echo ledger-ok > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"]
          ports:
            - containerPort: 8080
              name: http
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
---
apiVersion: v1
kind: Service
metadata:
  name: ledger
  namespace: p18-02-team-a
spec:
  selector:
    app.kubernetes.io/name: ledger
  ports:
    - name: http
      port: 8080
      targetPort: http
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ledger-client
  namespace: p18-02-team-a
  labels:
    app.kubernetes.io/name: ledger-client
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: ledger-client
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ledger-client
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX # busybox:1.36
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
YAML

cat >team-b.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata:
  name: workload
  namespace: p18-02-team-b
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: intruder
  namespace: p18-02-team-b
  labels:
    app.kubernetes.io/name: intruder
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: intruder
  template:
    metadata:
      labels:
        app.kubernetes.io/name: intruder
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: $BUSYBOX # busybox:1.36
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
YAML

# INSECURE ON PURPOSE: this workload names its image by tag, which the policy
# exists to refuse. It carries the rest of the baseline.
cat >legacy-batch.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: legacy-batch
  namespace: p18-02-team-b
  labels:
    app.kubernetes.io/name: legacy-batch
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: legacy-batch
  template:
    metadata:
      labels:
        app.kubernetes.io/name: legacy-batch
    spec:
      serviceAccountName: workload
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: busybox:1.36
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
YAML

echo '## step 1: download the Kyverno CLI and check it against the published SHA-256'
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  asset=kyverno-cli_${KYVERNO}_linux_x86_64.tar.gz ;;
  Linux-aarch64) asset=kyverno-cli_${KYVERNO}_linux_arm64.tar.gz ;;
  Darwin-arm64)  asset=kyverno-cli_${KYVERNO}_darwin_arm64.tar.gz ;;
  Darwin-x86_64) asset=kyverno-cli_${KYVERNO}_darwin_x86_64.tar.gz ;;
  *) echo "no Kyverno CLI build for $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac
ASSET=$asset
run <<'CMD'
base=https://github.com/kyverno/kyverno/releases/download/$KYVERNO
curl -fsSL -o checksums.txt "$base/checksums.txt" && curl -fsSL -o "$ASSET" "$base/$ASSET"
verify checksums.txt "$CHECKSUMS_SHA256"
verify "$ASSET" "$(awk -v a="$ASSET" '$2 == a {print $1}' checksums.txt)"
CMD
mkdir -p bin && tar -xzf "$asset" -C bin kyverno
export PATH="$work/bin:$PATH"
run <<'CMD'
kyverno version | head -1
CMD

echo '## step 2: the same policy on two manifests, the way a pull request runs it'
# The namespaceSelector reads namespace labels, which the CLI does not have, so
# the pull-request copy of the policy leaves out those three lines.
grep -v -E 'namespaceSelector:|matchLabels:|security.example/guardrail' policy.yaml > policy-ci.yaml
run <<'CMD'
kyverno apply policy-ci.yaml --resource team-a.yaml; echo "exit=$?"
CMD
echo '## step 3: a manifest that names its image by tag, deliberately: the CLI exits 1'
run <<'CMD'
kyverno apply policy-ci.yaml --resource legacy-batch.yaml; echo "exit=$?"
CMD

echo '## part 2: the guardrail, then the gate, on a kind cluster you own'
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "part 2 refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
if kubectl get crd -o name 2>/dev/null | grep -q 'kyverno\.io'; then
  echo "part 2 refused: Kyverno is already installed on this cluster" >&2; exit 2
fi
have_cluster=1

echo '## step 4: no p18-02 namespace from an earlier run is left'
kubectl delete ns $NAMESPACES --ignore-not-found --wait=false >/dev/null 2>&1
for i in $(seq 1 60); do
  left=$(kubectl get ns $NAMESPACES --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [ "$left" = 0 ] && break
  sleep 5
done
if [ "$left" = 0 ]; then echo 'none left'; else echo 'a p18-02 namespace is still terminating; rerun later' >&2; exit 2; fi
echo

echo '## step 5: four namespaces, each at restricted for enforce, audit and warn'
{
  for ns in p18-02-kyverno p18-02-exceptions; do
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n' "$ns"; psa_labels; echo '---'
  done
  for ns in p18-02-team-a p18-02-team-b; do
    printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: %s\n  labels:\n    security.example/guardrail: p18-02\n' "$ns"; psa_labels; echo '---'
  done
} | sed '$d' > namespaces.yaml
run <<'CMD'
kubectl apply -f namespaces.yaml
CMD
run <<'CMD'
kubectl get ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b -L pod-security.kubernetes.io/enforce -L security.example/guardrail
CMD

cat >rbac.yaml <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: team-deployer
  namespace: p18-02-team-b
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: deploy
  namespace: p18-02-team-b
rules:
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: deploy
  namespace: p18-02-team-b
subjects:
  - kind: ServiceAccount
    name: team-deployer
    namespace: p18-02-team-b
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: deploy
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: approver
  namespace: p18-02-exceptions
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: approve-exceptions
  namespace: p18-02-exceptions
rules:
  - apiGroups: ["policies.kyverno.io"]
    resources: ["policyexceptions"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: approve-exceptions
  namespace: p18-02-exceptions
subjects:
  - kind: ServiceAccount
    name: approver
    namespace: p18-02-exceptions
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: approve-exceptions
YAML
echo '## step 6: two identities, a team deployer and a platform approver, each in one namespace'
run <<'CMD'
kubectl apply -f rbac.yaml
CMD

echo '## step 7: the workloads that exist before any policy does'
run <<'CMD'
kubectl apply -f team-a.yaml
CMD
run <<'CMD'
kubectl apply -f team-b.yaml
CMD
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f legacy-batch.yaml
CMD
for d in p18-02-team-a/ledger p18-02-team-a/ledger-client p18-02-team-b/intruder p18-02-team-b/legacy-batch; do
  kubectl -n "${d%/*}" rollout status "deploy/${d#*/}" --timeout=240s >/dev/null 2>&1
done
run <<'CMD'
kubectl get deploy -A -l 'app.kubernetes.io/name in (ledger,ledger-client,intruder,legacy-batch)' -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image
CMD

echo '## step 8: install Kyverno, the chart checked against its published digest and every image pinned'
run <<'CMD'
curl -fsSL -o kyverno-$CHART.tgz https://kyverno.github.io/kyverno/kyverno-$CHART.tgz
echo "the repository index lists this digest: $(curl -fsSL https://kyverno.github.io/kyverno/index.yaml | grep -c "digest: $CHART_SHA256")"
verify kyverno-$CHART.tgz "$CHART_SHA256"
CMD
run <<'CMD'
helm upgrade --install kyverno ./kyverno-$CHART.tgz --namespace p18-02-kyverno --wait --timeout 8m \
  --set admissionController.replicas=1 --set reportsController.replicas=1 \
  --set backgroundController.enabled=false --set cleanupController.enabled=false \
  --set features.policyExceptions.enabled=true --set features.policyExceptions.namespace=p18-02-exceptions \
  --set admissionController.container.image.tag=$KYVERNO@$D_KYVERNO \
  --set admissionController.initContainer.image.tag=$KYVERNO@$D_KYVERNOPRE \
  --set reportsController.image.tag=$KYVERNO@$D_REPORTS \
  --set upgrade.legacyPolicyCheck.image.tag=$KYVERNO@$D_CLI \
  --set crds.migration.image.tag=$KYVERNO@$D_CLI \
  --set webhooksCleanup.image.tag=$KYVERNO@$D_READINESS \
  --set test.image.tag=$KYVERNO@$D_READINESS 2>&1 | grep -E '^(NAME|STATUS|Error)'
CMD
run <<'CMD'
helm list -n p18-02-kyverno -o json | jq -r '.[] | .name + " " + .chart + " " + .app_version + " " + .status'
CMD
run <<'CMD'
kubectl -n p18-02-kyverno get deploy
CMD
run <<'CMD'
kubectl -n p18-02-kyverno get pods -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sed 's/@sha256:\(.\{12\}\).*/@sha256:\1.../' | sort -u
CMD

echo '## step 9: the guardrail: the policy warns and records, and refuses nothing'
run <<'CMD'
kubectl apply -f policy.yaml
CMD
sed 's/legacy-batch/report-export/g' legacy-batch.yaml > report-export.yaml
for i in $(seq 1 60); do
  kubectl --as="$DEPLOYER" apply --dry-run=server -f report-export.yaml 2>&1 | grep -qi warning && break
  sleep 2
done
run <<'CMD'
kubectl get "$VPOL" "$POLICY" -o jsonpath='{.spec.validationActions}{"\n"}'
CMD

echo '## step 10: a new tag-pinned Deployment is admitted, with a warning'
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f report-export.yaml
CMD

# One line per Deployment that a policy report has a result for.
reports() {
  kubectl get policyreports.wgpolicyk8s.io -A -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.namespace | startswith("p18-02-"))
    | select(.scope.kind == "Deployment")
    | .metadata.namespace + "/" + .scope.name + " " + ([.results[] | select(.policy == "require-image-digest") | .result] | unique | join(","))' | sort
}
echo '## step 11: what the policy found, including on a workload that was already running'
for i in $(seq 1 36); do
  [ "$(reports | grep -c fail)" -ge 2 ] && break
  sleep 5
done
run <<'CMD'
reports
CMD
echo '## debug: the shape of the reports'
kubectl get policyreports.wgpolicyk8s.io -A 2>&1 | head -20
kubectl get policyreports.wgpolicyk8s.io -n p18-02-team-b -o json 2>&1 | jq -c '.items[] | {n:.metadata.name, scope, summary, results:[.results[]? | {policy,rule,result,message}]}' 2>&1 | head -12
echo

echo '## step 12: the team fixes legacy-batch, a one-line change from a tag to a digest'
sed "s#image: busybox:1.36#image: $BUSYBOX#" legacy-batch.yaml > legacy-batch-fixed.yaml
run <<'CMD'
diff legacy-batch.yaml legacy-batch-fixed.yaml
CMD
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f legacy-batch-fixed.yaml
CMD
kubectl -n p18-02-team-b rollout status deploy/legacy-batch --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl --as="$DEPLOYER" delete -f report-export.yaml
CMD
for i in $(seq 1 60); do
  [ "$(reports | grep -c fail)" = 0 ] && break
  sleep 5
done
run <<'CMD'
reports
CMD

echo '## step 13: the gate: the same policy, now with Deny'
run <<'CMD'
kubectl patch "$VPOL" "$POLICY" --type merge -p '{"spec":{"validationActions":["Deny","Audit"]}}'
CMD
for i in $(seq 1 60); do
  kubectl --as="$DEPLOYER" apply --dry-run=server -f report-export.yaml 2>&1 | grep -q 'denied' && break
  sleep 2
done
echo '## step 14: a tag-pinned Deployment, deliberately: refused at admission'
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f report-export.yaml
CMD
run <<'CMD'
kubectl -n p18-02-team-b get deploy -o name
CMD
echo '## step 15: the fixed Deployment still applies'
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f legacy-batch-fixed.yaml
CMD

echo '## part 3: who may override the gate'
echo '## step 16: what each identity may do'
run <<'CMD'
echo "team deployer, create deployments in its namespace: $(kubectl auth can-i create deployments -n p18-02-team-b --as="$DEPLOYER")"
echo "team deployer, patch the policy:                    $(kubectl auth can-i patch "$VPOL" --as="$DEPLOYER")"
echo "team deployer, relabel its namespace:               $(kubectl auth can-i patch namespace p18-02-team-b --as="$DEPLOYER")"
echo "team deployer, create an exception:                 $(kubectl auth can-i create "$POLEX" -n p18-02-exceptions --as="$DEPLOYER")"
echo "platform approver, create an exception:             $(kubectl auth can-i create "$POLEX" -n p18-02-exceptions --as="$APPROVER")"
echo "platform approver, patch the policy:                $(kubectl auth can-i patch "$VPOL" --as="$APPROVER")"
echo "platform approver, create deployments in team-b:    $(kubectl auth can-i create deployments -n p18-02-team-b --as="$APPROVER")"
CMD

echo '## step 17: a team asks for an exception for batch-import, and its own identity cannot grant one'
sed 's/legacy-batch/batch-import/g' legacy-batch.yaml > batch-import.yaml
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f batch-import.yaml
CMD
exp=$(date -u -d '+30 days' +%F 2>/dev/null || date -u -v+30d +%F)
cat >exception.yaml <<YAML
apiVersion: policies.kyverno.io/v1
kind: PolicyException
metadata:
  name: batch-import
  namespace: p18-02-exceptions
  annotations:
    security.example/exception-reason: "Vendor job image is only published by tag. Digest requested from the vendor."
    security.example/exception-owner: "team-b"
    security.example/exception-approver: "platform-security"
    security.example/exception-expires: "$exp"
spec:
  policyRefs:
    - name: require-image-digest
      kind: ValidatingPolicy
  matchConditions:
    - name: batch-import-in-team-b
      expression: "object.metadata.namespace == 'p18-02-team-b' && object.metadata.name.matches('^batch-import(-[a-z0-9]+)*$')"
YAML
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f exception.yaml
CMD

echo '## step 18: the platform approver grants it, with a reason, an owner, an approver and a date'
run <<'CMD'
kubectl --as="$APPROVER" apply -f exception.yaml
CMD
sleep 5
for i in $(seq 1 30); do
  kubectl --as="$DEPLOYER" apply --dry-run=server -f batch-import.yaml 2>&1 | grep -q 'denied' || break
  sleep 2
done
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f batch-import.yaml
CMD
kubectl -n p18-02-team-b rollout status deploy/batch-import --timeout=240s >/dev/null 2>&1
run <<'CMD'
kubectl -n p18-02-team-b get deploy batch-import legacy-batch
CMD
echo '## step 19: the exception is a skip in the report, and another tag-pinned workload is still refused'
for i in $(seq 1 24); do
  reports | grep -q 'batch-import.*skip' && break
  sleep 5
done
run <<'CMD'
reports
CMD
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f report-export.yaml
CMD

# A scheduled check: list each exception whose recorded date has passed.
cat >expiry-check.sh <<'SH'
#!/usr/bin/env bash
today=$(date -u +%F)
kubectl -n p18-02-exceptions get policyexceptions.policies.kyverno.io -o json | jq -r --arg today "$today" '
  .items[] | select(.metadata.annotations["security.example/exception-expires"] < $today)
  | "lapsed: " + .metadata.name + " expired " + .metadata.annotations["security.example/exception-expires"]
    + ", owner " + .metadata.annotations["security.example/exception-owner"]' | tee lapsed.txt
[ ! -s lapsed.txt ]
SH
echo '## step 20: a check that reads the dates, run now and then after the date has passed'
run <<'CMD'
bash expiry-check.sh; echo "exit=$?"
CMD
# The lab cannot wait 30 days. It moves the date to one that has passed. The
# engine never read the date, so it behaves as it would the day after expiry.
past=$(date -u -d '-1 day' +%F 2>/dev/null || date -u -v-1d +%F)
run <<'CMD'
kubectl --as="$APPROVER" -n p18-02-exceptions annotate "$POLEX" batch-import --overwrite security.example/exception-expires="$past"
bash expiry-check.sh; echo "exit=$?"
CMD
echo '## step 21: the engine still honours the exception, because it does not read the date'
sed 's/sleep", "3600"/sleep", "3601"/' batch-import.yaml > batch-import-v2.yaml
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f batch-import-v2.yaml
CMD

echo '## step 22: the revoke: the approver deletes the exception, and the next change is refused'
run <<'CMD'
kubectl --as="$APPROVER" -n p18-02-exceptions delete "$POLEX" batch-import
CMD
sed 's/sleep", "3600"/sleep", "3602"/' batch-import.yaml > batch-import-v3.yaml
for i in $(seq 1 30); do
  kubectl --as="$DEPLOYER" apply --dry-run=server -f batch-import-v3.yaml 2>&1 | grep -q 'denied' && break
  sleep 2
done
run <<'CMD'
kubectl --as="$DEPLOYER" apply -f batch-import-v3.yaml
CMD
echo '## step 23: the running workload is untouched by the revoke'
run <<'CMD'
kubectl -n p18-02-team-b get deploy batch-import -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,COMMAND:.spec.template.spec.containers[0].command
CMD

echo '## part 4: defence in depth on one threat'
cat >netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-ingress
  namespace: p18-02-team-a
spec:
  podSelector: {}
  policyTypes: ["Ingress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ledger-from-its-client
  namespace: p18-02-team-a
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: ledger
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/name: ledger-client
      ports:
        - protocol: TCP
          port: 8080
YAML
# One request from a Pod, retried while the target starts, with a short timeout.
req() {
  kubectl -n "$1" exec "deploy/$2" -- wget -q -T 3 -O- http://ledger.p18-02-team-a.svc.cluster.local:8080/
}
echo '## step 24: the threat: Pod Security and the Kyverno gate both admitted the intruder, so it reaches the ledger in team-a (deliberate: no NetworkPolicy yet)'
for i in $(seq 1 10); do req p18-02-team-b intruder >/dev/null 2>&1 && break; sleep 3; done
run <<'CMD'
req p18-02-team-b intruder
CMD
echo '## step 25: the layer that was missing: a default-deny ingress policy and one allow'
run <<'CMD'
kubectl apply -f netpol.yaml
CMD
for i in $(seq 1 30); do req p18-02-team-b intruder >/dev/null 2>&1 || break; sleep 2; done
echo '## step 26: the intruder is refused, the ledger client is not'
run <<'CMD'
req p18-02-team-b intruder; echo "exit=$?"
CMD
run <<'CMD'
req p18-02-team-a ledger-client; echo "exit=$?"
CMD

echo '## step 27: clean up what this run created'
run <<'CMD'
kubectl delete "$VPOL" "$POLICY" --ignore-not-found
CMD
run <<'CMD'
helm uninstall kyverno --namespace p18-02-kyverno --no-hooks
CMD
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
run <<'CMD'
kubectl delete ns p18-02-kyverno p18-02-exceptions p18-02-team-a p18-02-team-b --wait=false
CMD
kubectl get crd -o name 2>/dev/null | grep -E 'kyverno\.io|wgpolicyk8s\.io|openreports' | xargs -r kubectl delete --ignore-not-found --wait=false >/dev/null 2>&1
kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -i kyverno | xargs -r kubectl delete --ignore-not-found >/dev/null 2>&1
for i in $(seq 1 40); do
  [ "$(kubectl get ns $NAMESPACES --ignore-not-found --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ] && break
  sleep 3
done
echo '## step 28: nothing of the lab remains'
run <<'CMD'
echo "namespaces: $(kubectl get ns --no-headers 2>/dev/null | grep -c p18-02-)"
echo "kyverno CRDs: $(kubectl get crd -o name 2>/dev/null | grep -cE 'kyverno\.io|wgpolicyk8s\.io')"
echo "kyverno webhooks: $(kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o name 2>/dev/null | grep -ci kyverno)"
echo "kyverno cluster roles: $(kubectl get clusterrole,clusterrolebinding -o name 2>/dev/null | grep -ci kyverno)"
CMD
