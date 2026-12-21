#!/usr/bin/env bash
# Chapter 07.09: CI engines on Kubernetes, Jenkins and gitlab-ci-local. Tier A (kind).
#
# Part A. Jenkins LTS from its Helm chart on a kind cluster, configured as code
# (JCasC) with no clicks: the controller in a restricted namespace, one agent Pod
# per build in a second namespace, a declarative Jenkinsfile that vets and tests
# the catalog service, builds it with rootless BuildKit, pushes it to a registry
# with a credential from a Kubernetes Secret and records the digest. It shows what
# the agent's ServiceAccount may do, what a Pod Security level is worth as a
# boundary (and a ValidatingAdmissionPolicy that narrows the one privileged
# namespace), the plugin list to pin, and a backup of the controller's home.
# Part B. gitlab-ci-local runs the same pipeline translated to .gitlab-ci.yml.
#
# What it creates. It runs only against a kind cluster the kubectl context points
# at (the context must start with kind-). In it: namespaces p07-09-jenkins and
# p07-09-registry (restricted) and p07-09-builds (enforce privileged, audit and warn
# baseline, because rootless BuildKit needs seccomp Unconfined; registered in
# security/namespace-exceptions.yaml), a Jenkins release named j, a registry:3
# Deployment with htpasswd, NetworkPolicies, one ValidatingAdmissionPolicy, and a
# few short-lived probe Pods. It deletes all of it. Part B starts containers on the
# machine's Docker engine and removes them. Nothing here reaches a cloud: the
# downloads are the tools (GitHub, the chart repositories), images (Docker Hub,
# ghcr.io, gcr.io) and the Jenkins plugins (updates.jenkins.io). On a runner VM
# only, if Ubuntu restricts unprivileged user namespaces, the script lifts that
# sysctl on the throwaway VM; elsewhere it stops and tells you what to set.
#
# The cluster. The harness builds it from kind/cluster-restricted-default.yaml with
# etcd running unsafe-no-fsync: a lab cluster is disposable. Never set that on a
# cluster whose data you need.
#
# Tools. helm (3.22.1) and kubectl come from the machine and the script checks the
# helm version. The charts are checked against the digest in the repository index
# and a pin. gitlab-ci-local 4.79.1 is downloaded at a pinned release and checked
# against the pin and the digest GitHub publishes for the asset; a mismatch stops
# Part B before the file is unpacked. Third-party images are pinned by digest.
# Steps that induce a failure are labelled "deliberate".
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
# Read commands from stdin, one per line, and run each as run() does.
each() { local line; while IFS= read -r line; do [ -n "$line" ] || continue; printf '$ %s\n' "$line"; eval "$line" 2>&1 </dev/null; echo; done; }
STEP=0
step() { STEP=$((STEP+1)); echo "## step $STEP: $1"; }
FAILS=0
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then echo "check: $d: ok"; else echo "check: $d: FAILED"; FAILS=$((FAILS+1)); fi; echo; }
wait_until() { local limit=$1 t0=$SECONDS; shift; until "$@" >/dev/null 2>&1; do [ $((SECONDS-t0)) -ge "$limit" ] && return 1; sleep 3; done; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CI="$REPO/full-guide/examples/bookstore/ci"
CATALOG="$REPO/full-guide/examples/bookstore/app/catalog"
[ -f "$CI/jenkins/Jenkinsfile" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in kubectl helm jq curl git tar; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done
helm version --template '{{.Version}}' 2>/dev/null | grep -q '^v3\.22\.1' || { echo "helm v3.22.1 is required" >&2; exit 2; }
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "refusing to run: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;; esac
NODE="${ctx#kind-}-control-plane"
docker inspect "$NODE" >/dev/null 2>&1 || { echo "no kind node container $NODE" >&2; exit 2; }
for ns in p07-09-jenkins p07-09-registry p07-09-builds; do
  kubectl get ns "$ns" >/dev/null 2>&1 && { echo "namespace $ns exists; delete it first" >&2; exit 2; }
done
for p in 18080 15000; do
  curl -s -m 1 -o /dev/null "http://127.0.0.1:$p/" && { echo "port $p is taken" >&2; exit 2; }
done

NSJ=p07-09-jenkins NSR=p07-09-registry NSB=p07-09-builds
REGHOST=registry.p07-09-registry.svc.cluster.local:5000
BUILDKIT=moby/buildkit:v0.35.2-rootless@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585
REGISTRY_IMG=registry:3@sha256:5899cc96578f6bebce9d7cf8a910ced5f15b42ca5914544d2552ba8e89cfb92a # 3.1.4
HTTPD_IMG=httpd:2.4-alpine@sha256:5f1037c652aeef1cba075073b478cccb3427c3926acf939f838f3eba33425b34
CURL_IMG=curlimages/curl@sha256:d9b4541e214bcd85196d6e92e2753ac6d0ea699f0af5741f8c6cccbfcf00ef4b # 8.10.1
JENKINS_CHART=5.15.20 JENKINS_CHART_SHA=4de87517d4a04b4fe54471968da9dc83cab59d10e6a640f2a1028139a25d818f
GCL_V=4.79.1
J=http://127.0.0.1:18080

work=$(mktemp -d) && cd "$work" || exit 1
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
PF_PIDS=""
cleanup() {
  for p in $PF_PIDS; do kill "$p" 2>/dev/null; done
  helm uninstall j -n $NSJ >/dev/null 2>&1
  kubectl delete validatingadmissionpolicybinding p07-09-agent-pods --ignore-not-found >/dev/null 2>&1
  kubectl delete validatingadmissionpolicy p07-09-agent-pods --ignore-not-found >/dev/null 2>&1
  kubectl delete ns $NSJ $NSR $NSB --ignore-not-found --wait=false >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# chart_fetch REPO_URL CHART VERSION PINNED_SHA256: pull, compare with the digest in the
# repository index and with the pin, and remove the file unless both match.
chart_fetch() {
  local f="$2-$3.tgz" pub
  rm -f "$f"
  if helm pull "$2" --repo "$1" --version "$3" >/dev/null 2>&1 &&
    curl -fsSL -o "$2-index.yaml" "${1%/}/index.yaml" &&
    pub=$(awk -v n="$2" -v v="$3" '/^    digest:/{d=$2} /^    name:/{nm=$2} /^    version:/ && $2==v && nm==n {print d}' "$2-index.yaml") &&
    [ "$(sha256_of "$f")" = "$pub" ] && [ "$pub" = "$4" ]; then
    echo "chart $2 $3: sha256 ${4:0:16}... matches the index and the pin"
    return 0
  fi
  rm -f "$f"
  echo "chart_fetch: $2 $3 did not pass its digest checks; removed, not installing" >&2
  return 1
}
rand() { head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
jcurl() { curl -g -fsS -m 30 -u "admin:$JPW" "$@"; }
jpost() { local c; c=$(jcurl -c "$work/cj" "$J/crumbIssuer/api/json" | jq -r '.crumbRequestField+":"+.crumb'); jcurl -b "$work/cj" -H "$c" -X POST "$@"; }
phase() { kubectl -n "$1" get pod "$2" -o jsonpath='{.status.phase}' 2>/dev/null; }
ended() { case "$(phase "$1" "$2")" in Succeeded|Failed) return 0 ;; *) return 1 ;; esac; }
build1() { jcurl "$J/job/catalog-ci/api/json" | jq -e '.lastBuild.number==1'; }
no_pods() { [ -z "$(kubectl -n "$1" get pods -o name 2>/dev/null)" ]; }
pods_of() { kubectl -n "$1" get pods --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase 2>/dev/null | tr -s ' ' | paste -sd, -; }

# =============================== Part A ======================================
echo '## part A: Jenkins on kind, configured as code'

step "the cluster, and a host that lets a rootless builder create a user namespace"
each <<'CMD'
kubectl get nodes
kubectl version -o json | jq -r '"server " + .serverVersion.gitVersion'
helm version --template '{{.Version}}{{"\n"}}'
CMD
if [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null)" = 1 ]; then
  if [ "$GITHUB_ACTIONS" = true ] && sudo -n true 2>/dev/null; then
    echo "this runner VM restricts unprivileged user namespaces (Ubuntu 24.04 and later); the VM is thrown away, so the lab lifts it"
    each <<'CMD'
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
CMD
  else
    echo "this host sets kernel.apparmor_restrict_unprivileged_userns=1, which stops a rootless builder; set it to 0 yourself if you accept that" >&2
    exit 2
  fi
else
  echo "kernel.apparmor_restrict_unprivileged_userns is not set to 1 on this host"; echo
fi

step "three namespaces: the controller and the registry at restricted, the agents at privileged with a baseline warning"
cat >namespaces.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-jenkins
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-registry
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-builds
  labels:
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/audit: baseline
    pod-security.kubernetes.io/warn: baseline
YAML
cat >netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-jenkins}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-agents, namespace: p07-09-jenkins}
spec:
  podSelector:
    matchLabels: {app.kubernetes.io/component: jenkins-controller}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
      ports:
        - {protocol: TCP, port: 8080}
        - {protocol: TCP, port: 50000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-registry}
spec:
  podSelector: {}
  policyTypes: [Ingress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-builds, namespace: p07-09-registry}
spec:
  podSelector:
    matchLabels: {app: registry}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
      ports:
        - {protocol: TCP, port: 5000}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p07-09-builds}
spec:
  podSelector: {}
  policyTypes: [Ingress]
YAML
each <<'CMD'
kubectl apply -f namespaces.yaml
kubectl apply -f netpol.yaml 2>&1 | wc -l
kubectl get ns p07-09-jenkins p07-09-registry p07-09-builds -L pod-security.kubernetes.io/enforce,pod-security.kubernetes.io/warn
CMD

step "a registry with a password, and the credential as a Kubernetes Secret (its password is never printed)"
pw=$(rand)
docker run --rm --entrypoint htpasswd "$HTTPD_IMG" -Bbn ci-pusher "$pw" >htpasswd 2>/dev/null
[ -s htpasswd ] || { echo "no htpasswd file"; exit 1; }
auth=$(printf 'ci-pusher:%s' "$pw" | base64 | tr -d '\n')
printf '{"auths":{"%s":{"auth":"%s"}}}' "$REGHOST" "$auth" >config.json
printf '%s' "$pw" >password.txt
cat >registry.yaml <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: registry, namespace: p07-09-registry}
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: registry, namespace: p07-09-registry}
spec:
  replicas: 1
  selector:
    matchLabels: {app: registry}
  template:
    metadata:
      labels: {app: registry}
    spec:
      serviceAccountName: registry
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: registry
          image: $REGISTRY_IMG
          ports: [{containerPort: 5000}]
          env:
            - {name: REGISTRY_AUTH, value: htpasswd}
            - {name: REGISTRY_AUTH_HTPASSWD_REALM, value: lab}
            - {name: REGISTRY_AUTH_HTPASSWD_PATH, value: /auth/htpasswd}
          readinessProbe:
            tcpSocket: {port: 5000}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 256Mi}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: data, mountPath: /var/lib/registry}
            - {name: auth, mountPath: /auth, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: data, emptyDir: {}}
        - {name: tmp, emptyDir: {}}
        - name: auth
          secret: {secretName: registry-htpasswd}
---
apiVersion: v1
kind: Service
metadata: {name: registry, namespace: p07-09-registry}
spec:
  selector: {app: registry}
  ports: [{port: 5000, targetPort: 5000}]
YAML
kubectl -n $NSR create secret generic registry-htpasswd --from-file=htpasswd >/dev/null 2>&1
kubectl -n $NSB create serviceaccount p07-09-agent >/dev/null 2>&1
kubectl -n $NSB patch serviceaccount p07-09-agent -p '{"automountServiceAccountToken":false}' >/dev/null 2>&1
kubectl -n $NSB create secret generic registry-push --from-file=config.json --from-literal=username=ci-pusher --from-file=password=password.txt >/dev/null 2>&1
each <<'CMD'
kubectl apply -f registry.yaml
kubectl -n p07-09-registry rollout status deploy/registry --timeout=180s
kubectl -n p07-09-builds get secret registry-push -o json | jq -c '{name: .metadata.name, keys: (.data|keys)}'
CMD
kubectl -n $NSR port-forward svc/registry 15000:5000 >pf-registry.log 2>&1 &
PF_PIDS="$PF_PIDS $!"
wait_until 30 curl -s -m 2 -o /dev/null http://127.0.0.1:15000/v2/
echo "# the registry answers 401 to a request with no credential, 200 with the Secret's"
each <<'CMD'
curl -s -m 5 -o /dev/null -w 'no credential: HTTP %{http_code}\n' http://127.0.0.1:15000/v2/
curl -s -m 5 -o /dev/null -w 'with credential: HTTP %{http_code}\n' -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/
CMD

step "the builder Pod against each Pod Security level, then the rootless user namespace itself"
probe_yaml() { # NAME ALLOW_ESCALATION NAMESPACE SERVICEACCOUNT
cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $3, labels: {app: builder-probe}}
spec:
  restartPolicy: Never
  serviceAccountName: $4
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    runAsGroup: 1000
    fsGroup: 1000
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: buildkit
      image: $BUILDKIT
      command: ["rootlesskit", "sh", "-c", "id -u; cat /proc/self/uid_map"]
      env: [{name: XDG_RUNTIME_DIR, value: /run/user/1000}]
      resources:
        requests: {cpu: 50m, memory: 64Mi}
        limits: {memory: 256Mi}
      securityContext:
        allowPrivilegeEscalation: $2
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"], add: ["SETUID", "SETGID"]}
        seccompProfile: {type: Unconfined}
        appArmorProfile: {type: Unconfined}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
        - {name: run, mountPath: /run/user/1000}
        - {name: home, mountPath: /home/user/.local/tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
    - {name: run, emptyDir: {}}
    - {name: home, emptyDir: {}}
YAML
}
probe_yaml probe-restricted true $NSJ default >probe-restricted.yaml
probe_yaml probe-noesc false $NSB p07-09-agent >probe-noesc.yaml
probe_yaml probe-esc true $NSB p07-09-agent >probe-esc.yaml
echo "# deliberate: the builder's securityContext against the restricted namespace (server dry run)"
each <<'CMD'
kubectl apply --dry-run=server -f probe-restricted.yaml
CMD
echo "# the same Pod in the privileged namespace is admitted, with a baseline warning"
each <<'CMD'
kubectl apply -f probe-esc.yaml
CMD
echo "# deliberate: with allowPrivilegeEscalation false the image's newuidmap carries file capabilities, which no_new_privs blocks"
each <<'CMD'
kubectl apply -f probe-noesc.yaml
CMD
wait_until 240 ended $NSB probe-esc; wait_until 240 ended $NSB probe-noesc
each <<'CMD'
kubectl -n p07-09-builds get pods -l app=builder-probe
echo "--- probe-esc (allowPrivilegeEscalation true)"; kubectl -n p07-09-builds logs probe-esc | head -5
echo "--- probe-noesc (allowPrivilegeEscalation false)"; kubectl -n p07-09-builds logs probe-noesc | head -5
CMD
check "the rootless builder maps a user namespace when escalation is allowed" sh -c "kubectl -n $NSB logs probe-esc | grep -q '^0\$'"
kubectl -n $NSB delete pod -l app=builder-probe --wait=false >/dev/null 2>&1

step "Jenkins from its chart: the digest check, then helm install with the values file and the job as code"
kubectl -n $NSJ create configmap jenkinsfile --from-file=Jenkinsfile="$CI/jenkins/Jenkinsfile" >/dev/null 2>&1
cp "$CI/jenkins/values.yaml" "$CI/jenkins/jobs.yaml" .
chart_fetch https://charts.jenkins.io/ jenkins $JENKINS_CHART $JENKINS_CHART_SHA || { echo "Part A cannot continue"; exit 1; }
echo
T0=$SECONDS
each <<'CMD'
helm upgrade --install j ./jenkins-5.15.20.tgz -n p07-09-jenkins -f values.yaml --set-file controller.JCasC.configScripts.jobs=jobs.yaml --wait --timeout 9m 2>&1 | grep -E '^(NAME|STATUS|REVISION|Release|Error)'
CMD
echo "helm returned $((SECONDS-T0)) seconds after the install started"; echo
JPW=$(kubectl -n $NSJ get secret j-jenkins -o jsonpath='{.data.jenkins-admin-password}' 2>/dev/null | base64 -d)
kubectl -n $NSJ port-forward svc/j-jenkins 18080:8080 >pf-jenkins.log 2>&1 &
PF_PIDS="$PF_PIDS $!"
jenkins_diag() {
  kubectl -n $NSJ get pod j-jenkins-0 -o json | jq -r '.status.containerStatuses[]? | "\(.name): restarts=\(.restartCount) state=\(.state|keys[0]) last=\(.lastState|tostring|.[0:200])"'
  kubectl -n $NSJ get events --sort-by=.lastTimestamp 2>&1 | tail -8 | cut -c1-220
  for c in init jenkins; do echo "--- $c log (previous, then current), without stack frames"; kubectl -n $NSJ logs j-jenkins-0 -c $c --previous 2>/dev/null | grep -v '^[[:space:]]*at ' | tail -25 | cut -c1-220; kubectl -n $NSJ logs j-jenkins-0 -c $c 2>/dev/null | grep -v '^[[:space:]]*at ' | tail -25 | cut -c1-220; done
}
wait_until 180 jcurl "$J/api/json" || { echo "Jenkins does not answer"; jenkins_diag; exit 1; }
wait_until 120 jcurl "$J/job/catalog-ci/api/json" || echo "the job catalog-ci did not appear"
each <<'CMD'
kubectl -n p07-09-jenkins get pods,pvc
kubectl -n p07-09-jenkins get pod j-jenkins-0 -o json | jq -r '.spec.containers[] | "\(.name): image \(.image | split("@")[1][0:19])... readOnlyRootFilesystem=\(.securityContext.readOnlyRootFilesystem) allowPrivilegeEscalation=\(.securityContext.allowPrivilegeEscalation) seccomp=\(.securityContext.seccompProfile.type) drop=\(.securityContext.capabilities.drop // [] | join(","))"'
kubectl -n p07-09-jenkins exec j-jenkins-0 -c jenkins -- printenv JAVA_OPTS
CMD

step "configuration as code: what the running controller says it was configured with"
each <<'CMD'
jcurl "$J/api/json?tree=description,numExecutors,mode" | jq -c .
jcurl "$J/job/catalog-ci/api/json?tree=name,description,buildable" | jq -c .
kubectl -n p07-09-jenkins get cm j-jenkins-jenkins-jcasc-config -o jsonpath='{.data.jcasc-default-config\.yaml}' | grep -E 'namespace:|restrictedPssSecurityContext|jenkinsUrl|jenkinsTunnel|idleMinutes|serverUrl'
CMD
echo "# the plugin set the install resolved: the five pins and what they pulled in"
each <<'CMD'
jcurl "$J/pluginManager/api/json?depth=1&tree=plugins[shortName,version]" | jq -r '.plugins | length as $n | "installed plugins: \($n)", (.[] | select(.shortName | IN("kubernetes","workflow-aggregator","git","configuration-as-code","job-dsl","credentials","workflow-job")) | "\(.shortName):\(.version)")' | sort
CMD

step "what the controller and the agent ServiceAccount may do"
each <<'CMD'
kubectl auth can-i create pods -n p07-09-builds --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i get secrets -n p07-09-builds --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i create pods -n p07-09-jenkins --as=system:serviceaccount:p07-09-jenkins:j-jenkins
kubectl auth can-i get secrets -n p07-09-builds --as=system:serviceaccount:p07-09-builds:p07-09-agent
kubectl auth can-i create pods -n p07-09-builds --as=system:serviceaccount:p07-09-builds:p07-09-agent
kubectl -n p07-09-builds get role,rolebinding -o name
CMD

step "the NetworkPolicy at work: the registry from the builds namespace and from the Jenkins namespace"
cat >nettest.yaml <<YAML
apiVersion: v1
kind: Pod
metadata: {name: nettest, namespace: NS, labels: {app: nettest}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65532
    runAsGroup: 65532
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: curl
      image: $CURL_IMG
      command: ["curl", "-s", "-m", "5", "-o", "/dev/null", "-w", "HTTP %{http_code}\n", "http://$REGHOST/v2/"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
YAML
for ns in $NSB $NSJ; do sed "s/namespace: NS/namespace: $ns/" nettest.yaml >"nettest-$ns.yaml"; done
kubectl apply -f nettest-$NSB.yaml >/dev/null 2>&1
kubectl apply -f nettest-$NSJ.yaml >/dev/null 2>&1
wait_until 120 ended $NSB nettest; wait_until 120 ended $NSJ nettest
each <<'CMD'
echo "from p07-09-builds (allowed by the policy; no credential): $(kubectl -n p07-09-builds logs nettest 2>&1 | tail -1)"
echo "from p07-09-jenkins (deliberate, no allow rule): $(kubectl -n p07-09-jenkins logs nettest 2>&1 | tail -1)"
CMD
kubectl -n $NSB delete pod nettest --wait=false >/dev/null 2>&1
kubectl -n $NSJ delete pod nettest --wait=false >/dev/null 2>&1

step "a build: an agent Pod appears, runs four stages and is removed"
BUILD_LIMIT=1500
jpost "$J/job/catalog-ci/build" -o /dev/null -w 'trigger: HTTP %{http_code}\n'
echo
wait_until 120 build1
T1=$SECONDS; last=""; BUILD_RESULT=TIMEOUT
while [ $((SECONDS-T1)) -lt $BUILD_LIMIT ]; do
  now=$(pods_of $NSB)
  [ "$now" != "$last" ] && { echo "t=$((SECONDS-T1))s agent Pods in p07-09-builds: ${now:-none}"; last=$now; }
  ap=$(kubectl -n $NSB get pods -o name 2>/dev/null | head -1)
  if [ -n "$ap" ] && echo "$now" | grep -q Running; then
    for c in jnlp go buildkit; do
      v=$(kubectl -n $NSB exec "${ap#pod/}" -c $c -- cat /sys/fs/cgroup/memory.stat 2>/dev/null | awk '/^anon /{printf "%d", $2/1048576}')
      case "$c" in jnlp) [ "${v:-0}" -gt "${PK_jnlp:-0}" ] && PK_jnlp=$v ;; go) [ "${v:-0}" -gt "${PK_go:-0}" ] && PK_go=$v ;; buildkit) [ "${v:-0}" -gt "${PK_buildkit:-0}" ] && PK_buildkit=$v ;; esac
    done
    nm=$(docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{u=$1; if (u ~ /GiB/) {sub("GiB","",u); printf "%d", u*1024} else {sub("MiB","",u); printf "%d", u}}')
    [ "${nm:-0}" -gt "${NODEPEAK:-0}" ] && NODEPEAK=$nm
  fi
  res=$(jcurl "$J/job/catalog-ci/1/api/json?tree=building,result" 2>/dev/null | jq -r 'select(.building==false)|.result')
  [ -n "$res" ] && { BUILD_RESULT=$res; break; }
  sleep 4
done
echo "build 1 finished: $BUILD_RESULT after $((SECONDS-T1)) seconds"
echo "memory held by the agent Pod's containers (anonymous memory, highest of the samples taken every few seconds): jnlp ${PK_jnlp:-?} MiB, go ${PK_go:-?} MiB, buildkit ${PK_buildkit:-?} MiB"
echo "the kind node container (docker stats working set), highest sample while the agent Pod ran: ${NODEPEAK:-?} MiB"; echo
jcurl "$J/job/catalog-ci/1/consoleText" >console.txt 2>/dev/null
each <<'CMD'
grep -E 'checked out|^\[Pipeline\] \{ \(|ok[[:space:]]+github|coverage:|built: sha256|registry says|Finished:' console.txt | cut -c1-150
CMD
if [ "$BUILD_RESULT" != SUCCESS ]; then echo "--- the end of the build log"; tail -40 console.txt | cut -c1-200; fi
check "the pipeline succeeded" [ "$BUILD_RESULT" = SUCCESS ]
wait_until 90 no_pods $NSB
each <<'CMD'
kubectl -n p07-09-builds get pods
CMD

step "the digest: the build's artifact, and the registry read independently"
jcurl "$J/job/catalog-ci/1/artifact/digest.txt" >digest-artifact.txt 2>/dev/null
curl -s -I -u "ci-pusher:$(cat password.txt)" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' http://127.0.0.1:15000/v2/bookstore/catalog/manifests/b1 | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' >digest-registry.txt
each <<'CMD'
echo "artifact digest.txt: $(cat digest-artifact.txt)"
echo "registry manifest:   $(cat digest-registry.txt)"
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/_catalog
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/bookstore/catalog/tags/list
CMD
check "the artifact and the registry agree on one digest" sh -c '[ -s digest-artifact.txt ] && [ "$(cat digest-artifact.txt)" = "$(cat digest-registry.txt)" ]'

step "deliberate: the controller's identity creates a privileged Pod in the agent namespace, before and after a policy"
cat >evil.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: evil, namespace: p07-09-builds}
spec:
  hostNetwork: true
  containers:
    - name: c
      image: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
      command: ["sleep", "60"]
      securityContext: {privileged: true}
      volumeMounts: [{name: host, mountPath: /host}]
  volumes:
    - name: host
      hostPath: {path: /}
YAML
cat >vap.yaml <<'YAML'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: p07-09-agent-pods}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
  variables:
    - name: all
      expression: "object.spec.containers + (has(object.spec.initContainers) ? object.spec.initContainers : [])"
  validations:
    - expression: "!has(object.spec.hostNetwork) || !object.spec.hostNetwork"
      message: "agent Pods may not use the host network"
    - expression: "!has(object.spec.volumes) || !object.spec.volumes.exists(v, has(v.hostPath))"
      message: "agent Pods may not mount host paths"
    - expression: "variables.all.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || !c.securityContext.privileged)"
      message: "agent containers may not be privileged"
    - expression: "variables.all.all(c, !has(c.securityContext) || !has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || c.securityContext.capabilities.add.all(x, c.name == 'buildkit' && x in ['SETUID', 'SETGID']))"
      message: "only the container named buildkit may add capabilities, and only SETUID and SETGID"
    - expression: "variables.all.all(c, c.name == 'buildkit' || !has(c.securityContext) || !has(c.securityContext.seccompProfile) || c.securityContext.seccompProfile.type != 'Unconfined')"
      message: "only the container named buildkit may use an Unconfined seccomp profile"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p07-09-agent-pods}
spec:
  policyName: p07-09-agent-pods
  validationActions: [Deny]
  matchResources:
    namespaceSelector:
      matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
YAML
echo "# before the policy: the privileged namespace admits a privileged hostPath Pod from the controller's ServiceAccount"
each <<'CMD'
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml
CMD
each <<'CMD'
kubectl apply -f vap.yaml
CMD
denied() { kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml 2>&1 | grep -q 'denied request'; }
wait_until 60 denied
echo "# after the policy: refused for the same identity, and the builder's own shape still passes"
each <<'CMD'
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml 2>&1 | cut -c1-400
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f probe-esc.yaml 2>&1 | grep -v '^Warning'
CMD
check "the policy refuses the privileged hostPath Pod" denied

step "operations: back up the controller's home volume, and what the backup holds"
kubectl -n $NSJ exec j-jenkins-0 -c jenkins -- tar -czf - -C /var/jenkins_home config.xml jobs secrets >jenkins-home.tgz 2>/dev/null
each <<'CMD'
ls -l jenkins-home.tgz | awk '{print "backup bytes: " $5}'
tar -tzf jenkins-home.tgz | grep -E '^(config.xml|jobs/catalog-ci/(config.xml|builds/1/build.xml)|secrets/(master.key|hudson.util.Secret))$'
CMD
check "the backup holds the job, its first build and the key files" sh -c "tar -tzf jenkins-home.tgz | grep -q 'jobs/catalog-ci/builds/1/build.xml' && tar -tzf jenkins-home.tgz | grep -q 'secrets/master.key'"

# =============================== Part B ======================================
echo '## part B: the pipeline translated to .gitlab-ci.yml, run with gitlab-ci-local'
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch=unknown ;; esac
case "$os-$arch" in
  linux-amd64)  GCL_SHA=ed61487afc8ff7a4dd1402e9c8fb1735295ae15018404cd89619120cf9188fa2 ;;
  linux-arm64)  GCL_SHA=4aa85f3e7b48301678b3a6e2a1b8304ccf8d095e935b0005e2b5bd056c42d2eb ;;
  darwin-arm64) GCL_SHA=d91ec38508c3abc59cc1036eb00836f8915cd5485cce8fa9a4843617d281facc ;;
  darwin-amd64) GCL_SHA=2c4f675e1c95d849e96fd5842b76341b83c56e51652bf2c29c6a1897949ee18c ;;
  *) GCL_SHA= ;;
esac
GCL_FILE=gitlab-ci-local-$os-$arch.tar.gz
GCL_OK=0
step "gitlab-ci-local $GCL_V: download, then compare with the pin and with GitHub's published digest"
if [ -n "$GCL_SHA" ]; then
  mkdir -p gcl-dl bin
  curl -fsSL -o "gcl-dl/$GCL_FILE" "https://github.com/firecow/gitlab-ci-local/releases/download/$GCL_V/$GCL_FILE"
  pub=$(for i in 1 2 3; do curl -fsSL "https://api.github.com/repos/firecow/gitlab-ci-local/releases/tags/$GCL_V" 2>/dev/null | jq -r --arg n "$GCL_FILE" '.assets[]|select(.name==$n)|.digest' | sed 's/^sha256://' && break; sleep 5; done)
  got=$(sha256_of "gcl-dl/$GCL_FILE" 2>/dev/null)
  if [ -n "$got" ] && [ "$got" = "$GCL_SHA" ] && [ "$got" = "$pub" ]; then
    tar -xzf "gcl-dl/$GCL_FILE" -C bin && chmod +x bin/gitlab-ci-local && GCL_OK=1
    echo "$GCL_FILE: sha256 ${GCL_SHA:0:16}... matches the pin and the published digest"
  else
    rm -f "gcl-dl/$GCL_FILE"
    echo "$GCL_FILE: CHECKSUM MISMATCH or unreadable published digest; removed, Part B stops here"
  fi
else
  echo "no pinned release for $os-$arch; Part B stops here"
fi
echo
if [ "$GCL_OK" = 1 ]; then
  export PATH="$work/bin:$PATH"
  mkdir -p pipeline/ci
  cp -R "$CATALOG"/. pipeline/
  cp "$CI/gitlab/gitlab-ci.yml" pipeline/.gitlab-ci.yml
  cp "$CI/gitlab/templates.yml" pipeline/ci/templates.yml
  ( cd pipeline && git init -q -b main && git add -A && git -c user.name=lab -c user.email=lab@example.invalid commit -q -m 'catalog and its pipeline' && git config user.name lab && git config user.email lab@example.invalid && git remote add origin https://gitlab.example.invalid/lab/catalog.git && git update-ref refs/remotes/origin/main HEAD && git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main )
  nocolor() { sed 's/\x1b\[[0-9;]*[A-Za-z]//g'; }

  step "the jobs, stages and needs that gitlab-ci-local reads from the file"
  each <<'CMD'
gitlab-ci-local --version
(cd pipeline && gitlab-ci-local --list 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')
CMD

  step "the whole pipeline, jobs in Docker containers, two at a time"
  TB=$SECONDS
  ( cd pipeline && gitlab-ci-local --concurrency 2 --variable CI_DEFAULT_BRANCH=main 2>&1 | nocolor; exit "${PIPESTATUS[0]}" ) >gcl-run.txt
  GCL_RC=$?
  echo "gitlab-ci-local exit code $GCL_RC after $((SECONDS-TB)) seconds"; echo
  each <<'CMD'
grep -E 'starting|finished|PASS|FAIL|coverage:|catalog: OK|no leaks' gcl-run.txt | cut -c1-160 | head -40
CMD
  check "gitlab-ci-local exited 0 and every job finished" sh -c "[ $GCL_RC = 0 ] && [ \$(grep -c 'finished in' gcl-run.txt) -ge 7 ]"

  step "artifacts moved between jobs through .gitlab-ci-local/artifacts, and the manual job runs by name"
  each <<'CMD'
(cd pipeline && ls -1 .gitlab-ci-local/artifacts/build/dist .gitlab-ci-local/artifacts/unit 2>&1)
(cd pipeline && gitlab-ci-local --variable CI_DEFAULT_BRANCH=main deploy-staging 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g' | grep -E 'would roll|PASS|FAIL')
CMD

  step "deliberate: a multi-project trigger is something gitlab-ci-local cannot run"
  cat >pipeline/downstream.yml <<'YAML'
stages: [deploy]
downstream:
  stage: deploy
  trigger:
    project: group/other-project
YAML
  each <<'CMD'
(cd pipeline && gitlab-ci-local --file downstream.yml --list 2>&1 | sed 's/\x1b\[[0-9;]*[A-Za-z]//g')
CMD
fi

# ================================ footprint ==================================
step "the footprint: node memory, the memory the Pods held at their peak, the controller's own cgroup"
each <<CMD
docker stats --no-stream --format 'node container: {{.MemUsage}} ({{.MemPerc}} of the machine)' $NODE
cat /proc/pressure/memory
CMD
KP=$(docker exec "$NODE" find /sys/fs/cgroup -maxdepth 3 -type d \( -name kubepods.slice -o -name kubelet-kubepods.slice \) 2>/dev/null | head -1)
echo "cgroup of all Pods on the node: ${KP:-not found}"
if [ -n "$KP" ]; then
  echo "Pods peak (memory.peak, which counts page cache): $(docker exec "$NODE" cat "$KP/memory.peak" 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
  echo "Pods now (memory.current): $(docker exec "$NODE" cat "$KP/memory.current" 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
fi
echo "controller container, anonymous memory now: $(kubectl -n $NSJ exec j-jenkins-0 -c jenkins -- cat /sys/fs/cgroup/memory.stat 2>/dev/null | awk '/^anon /{printf "%.0f MiB\n", $2/1048576}')"
echo "controller container, memory.current now:   $(kubectl -n $NSJ exec j-jenkins-0 -c jenkins -- cat /sys/fs/cgroup/memory.current 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
echo "controller container, memory.peak:          $(kubectl -n $NSJ exec j-jenkins-0 -c jenkins -- cat /sys/fs/cgroup/memory.peak 2>/dev/null | awk '{printf "%.0f MiB\n", $1/1048576}')"
echo "total script time so far: $SECONDS seconds"
echo

step "cleanup"
echo "checks failed: $FAILS"
exit $([ "$FAILS" = 0 ] && echo 0 || echo 1)
