#!/usr/bin/env bash
# Chapter 07.09: CI engines on Kubernetes, Jenkins and gitlab-ci-local. Tier A (kind).
#
# Part A. Jenkins LTS from its Helm chart on a kind cluster, configured as code
# (JCasC) with no clicks: the controller in a restricted namespace, one agent Pod
# per build in a second namespace, a declarative Jenkinsfile that vets and tests
# the catalog service, builds it with rootless BuildKit, pushes it to a registry
# with a credential from a Kubernetes Secret and records the digest. It shows what
# the agent's ServiceAccount may do, what a Pod Security level is worth as a
# boundary (and a ValidatingAdmissionPolicy that holds the one privileged
# namespace to baseline except for a pinned builder, with its probes and a second
# build under it), the plugin list to pin, and a backup of the controller's home.
# Part B. gitlab-ci-local runs the same pipeline translated to .gitlab-ci.yml.
#
# What it creates. It runs only against a kind cluster the kubectl context points
# at (the context must start with kind-). In it: namespaces p07-09-jenkins and
# p07-09-registry (restricted) and p07-09-builds (enforce privileged, audit and warn
# baseline, because rootless BuildKit needs seccomp and AppArmor Unconfined and Pod
# Security has no per-container exception; a ValidatingAdmissionPolicy does the
# narrowing), a Jenkins release named j, a registry:3 Deployment with htpasswd,
# NetworkPolicies, two ValidatingAdmissionPolicies with their bindings (one for the
# Pods of p07-09-builds, one that refuses an enforce=privileged label on any other
# namespace), two more namespaces for the policy's probes (p07-09-other with no
# level, p07-09-old already enforce privileged), and a few short-lived probe Pods.
# The two namespaces above restricted, p07-09-builds and p07-09-old, are
# labelled in manifests with a literal label and both have an entry in
# security/namespace-exceptions.yaml. It deletes all of it. Part B starts
# containers on the machine's Docker engine and removes them. Nothing here
# reaches a cloud: the downloads are the tools (GitHub, the chart repositories),
# images (Docker Hub, ghcr.io, gcr.io) and the Jenkins plugins
# (updates.jenkins.io). On a runner VM only, if Ubuntu restricts unprivileged
# user namespaces, the script lifts that sysctl on the throwaway VM; elsewhere
# it stops and tells you what to set.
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
for ns in p07-09-jenkins p07-09-registry p07-09-builds p07-09-other p07-09-old; do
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
  kubectl delete validatingadmissionpolicybinding p07-09-agent-pods p07-09-privileged-namespaces --ignore-not-found >/dev/null 2>&1
  kubectl delete validatingadmissionpolicy p07-09-agent-pods p07-09-privileged-namespaces --ignore-not-found >/dev/null 2>&1
  kubectl delete ns $NSJ $NSR $NSB p07-09-other p07-09-old --ignore-not-found --wait=false >/dev/null 2>&1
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
build_n() { jcurl "$J/job/catalog-ci/api/json" | jq -e ".lastBuild.number==$1"; }
no_pods() { [ -z "$(kubectl -n "$1" get pods -o name 2>/dev/null)" ]; }
pods_of() { kubectl -n "$1" get pods --no-headers -o custom-columns=NAME:.metadata.name,PHASE:.status.phase 2>/dev/null | tr -s ' ' | paste -sd, -; }
# watch_build N: poll until build N ends, listing the agent Pods and sampling their memory.
# Sets BUILD_RESULT and saves the agent Pod as the API server stored it, in agent-N.json.
BUILD_LIMIT=1500
watch_build() {
  local n=$1 t1=$SECONDS last="" now ap c v nm res
  BUILD_RESULT=TIMEOUT
  while [ $((SECONDS-t1)) -lt $BUILD_LIMIT ]; do
    now=$(pods_of $NSB)
    [ "$now" != "$last" ] && { echo "t=$((SECONDS-t1))s agent Pods in p07-09-builds: ${now:-none}"; last=$now; }
    ap=$(kubectl -n $NSB get pods -o name 2>/dev/null | head -1)
    [ -n "$ap" ] && [ ! -s "agent-$n.json" ] && kubectl -n $NSB get pod "${ap#pod/}" -o json >"agent-$n.json" 2>/dev/null
    if [ -n "$ap" ] && echo "$now" | grep -q Running; then
      for c in jnlp go buildkit; do
        v=$(kubectl -n $NSB exec "${ap#pod/}" -c $c -- cat /sys/fs/cgroup/memory.stat 2>/dev/null | awk '/^anon /{printf "%d", $2/1048576}')
        case "$c" in jnlp) [ "${v:-0}" -gt "${PK_jnlp:-0}" ] && PK_jnlp=$v ;; go) [ "${v:-0}" -gt "${PK_go:-0}" ] && PK_go=$v ;; buildkit) [ "${v:-0}" -gt "${PK_buildkit:-0}" ] && PK_buildkit=$v ;; esac
      done
      nm=$(docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{u=$1; if (u ~ /GiB/) {sub("GiB","",u); printf "%d", u*1024} else {sub("MiB","",u); printf "%d", u}}')
      [ "${nm:-0}" -gt "${NODEPEAK:-0}" ] && NODEPEAK=$nm
    fi
    res=$(jcurl "$J/job/catalog-ci/$n/api/json?tree=building,result" 2>/dev/null | jq -r 'select(.building==false)|.result')
    [ -n "$res" ] && { BUILD_RESULT=$res; break; }
    sleep 4
  done
  echo "build $n finished: $BUILD_RESULT after $((SECONDS-t1)) seconds"
}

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
jpost "$J/job/catalog-ci/build" -o /dev/null -w 'trigger: HTTP %{http_code}\n'
echo
wait_until 120 build_n 1
watch_build 1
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

step "deliberate: privileged Pods in the agent namespace before and after an admission policy, the probes, and a second build under it"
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
cat >legacy.yaml <<'YAML'
apiVersion: v1
kind: Pod
metadata: {name: legacy, namespace: p07-09-builds}
spec:
  hostPID: true
  containers:
    - name: c
      image: busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
      command: ["sleep", "3600"]
YAML
cat >vap.yaml <<'YAML'
# Namespace p07-09-builds: enforce privileged, audit and warn baseline.
#
# Pod Security cannot say "privileged for this one container". Its level is a
# property of the namespace and applies to every Pod in it, so the exception
# for the builder's two Unconfined profiles would open the whole namespace.
# The level stays at privileged and this policy does the narrowing: every
# container, init container and ephemeral container meets the Pod Security
# baseline, every container except the pinned builder also meets the
# restricted rules this lab cares about, and the builder differs only in what
# rootless BuildKit needs.
#
# What the builder is: a container in spec.containers named buildkit whose
# image carries the pinned digest below. Only the digest is compared, so a
# registry mirror that rewrites the host or the repository path still matches.
# The test is
# a suffix match on a string, not a parse of the reference: an image with two
# digests passes it, and the kubelet then refuses to start the container. The
# digest must equal the one in BUILDKIT in 07-09.sh. An init container or an
# ephemeral container is never the builder.
#
# What pinning does not do: it pins the image, not what the container runs.
# Anyone who may create a Pod in this namespace can give the pinned image any
# command and args and get a shell with Unconfined seccomp and AppArmor, the
# two capabilities and allowPrivilegeEscalation true. The rules below are all
# it checks, and anything they do not name is open. Examples: the command,
# args and env, the image of every container except the builder, volumes other
# than hostPath, serviceAccountName, nodeName, priorityClassName, runAsGroup,
# shareProcessNamespace, automountServiceAccountToken, hostAliases, fsGroup and
# supplementalGroups. The boundary is who may create Pods here (the lab grants
# that only to the controller's ServiceAccount, and the policy does not
# enforce it), and one namespace per level of trust.
#
# Where it differs from Pod Security: it does not relax runAsNonRoot, runAsUser
# or procMount for a Pod with hostUsers false, and it has no volume-type allow
# list. The container field hostCgroupNamespace is behind the feature gate
# CgroupNamespacesSupport in Kubernetes 1.38 and absent from 1.37, so that rule
# does nothing on 1.37. The policy acts on new and updated Pods only:
# a Pod that predates it stays, and cannot be updated while it breaks a rule.
#
# The second policy, at the end, keeps the privileged level from spreading: no
# other namespace may be created or labelled enforce=privileged. It does not
# look at a namespace with no enforce label. That namespace takes the cluster's
# Pod Security default, so the policy keeps the level from spreading only where
# that default is baseline or restricted, as on the lab cluster. A stock
# cluster has no default, which means privileged. Read the PodSecurity entry
# in the API server's AdmissionConfiguration to see which one you have.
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
        # the last entry matches nothing before Kubernetes 1.38
        resources: ["pods", "pods/ephemeralcontainers", "pods/dynamic"]
  variables:
    - name: builderDigest
      expression: "'@sha256:0d706fe3ed5604c894881c3c2b15a15f786f90520c3e40d3954b93c03db52585'"
    - name: builders
      expression: >-
        object.spec.containers.filter(c,
        c.name == 'buildkit' && c.image.endsWith(variables.builderDigest))
    - name: others
      expression: >-
        object.spec.containers.filter(c,
        !(c.name == 'buildkit' && c.image.endsWith(variables.builderDigest)))
        + (has(object.spec.initContainers) ? object.spec.initContainers : [])
        + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers : [])
    - name: all
      expression: "variables.builders + variables.others"
  validations:
    # Baseline: HostProcess, host namespaces, host paths and ports, privileged.
    - expression: >-
        !object.spec.?securityContext.windowsOptions.hostProcess.orValue(false)
        && variables.all.all(c, !c.?securityContext.windowsOptions.hostProcess.orValue(false))
      message: "agent containers may not be HostProcess containers"
      reason: Forbidden
    - expression: "!object.spec.?hostNetwork.orValue(false)"
      message: "agent Pods may not use the host network"
      reason: Forbidden
    - expression: "!object.spec.?hostPID.orValue(false)"
      message: "agent Pods may not use the host PID namespace"
      reason: Forbidden
    - expression: "!object.spec.?hostIPC.orValue(false)"
      message: "agent Pods may not use the host IPC namespace"
      reason: Forbidden
    - expression: "variables.all.all(c, !c.?hostCgroupNamespace.orValue(false))"
      message: "agent containers may not use the host cgroup namespace"
      reason: Forbidden
    - expression: "!object.spec.?volumes.orValue([]).exists(v, has(v.hostPath))"
      message: "agent Pods may not mount host paths"
      reason: Forbidden
    - expression: "variables.all.all(c, c.?ports.orValue([]).all(p, p.?hostPort.orValue(0) == 0))"
      message: "agent containers may not use host ports"
      reason: Forbidden
    - expression: >-
        variables.all.all(c, [
        c.?livenessProbe.httpGet.host.orValue(''), c.?readinessProbe.httpGet.host.orValue(''),
        c.?startupProbe.httpGet.host.orValue(''), c.?livenessProbe.tcpSocket.host.orValue(''),
        c.?readinessProbe.tcpSocket.host.orValue(''), c.?startupProbe.tcpSocket.host.orValue(''),
        c.?lifecycle.postStart.httpGet.host.orValue(''), c.?lifecycle.preStop.httpGet.host.orValue(''),
        c.?lifecycle.postStart.tcpSocket.host.orValue(''), c.?lifecycle.preStop.tcpSocket.host.orValue('')
        ].all(h, h == ''))
      message: "agent containers may not set a host in a probe or a lifecycle hook"
      reason: Forbidden
    - expression: "variables.all.all(c, !c.?securityContext.privileged.orValue(false))"
      message: "agent containers may not be privileged"
      reason: Forbidden
    # Baseline: /proc, SELinux, sysctls.
    - expression: "variables.all.all(c, c.?securityContext.procMount.orValue('Default') == 'Default')"
      message: "agent containers may not unmask /proc"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.seLinuxOptions.type.orValue('')
        in ['', 'container_t', 'container_init_t', 'container_kvm_t', 'container_engine_t']
        && object.spec.?securityContext.seLinuxOptions.user.orValue('') == ''
        && object.spec.?securityContext.seLinuxOptions.role.orValue('') == ''
        && variables.all.all(c,
        c.?securityContext.seLinuxOptions.type.orValue('')
        in ['', 'container_t', 'container_init_t', 'container_kvm_t', 'container_engine_t']
        && c.?securityContext.seLinuxOptions.user.orValue('') == ''
        && c.?securityContext.seLinuxOptions.role.orValue('') == '')
      message: "SELinux: only the standard container types, and no user or role"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.sysctls.orValue([]).all(s, s.name in [
        'kernel.shm_rmid_forced', 'net.ipv4.ip_local_port_range',
        'net.ipv4.ip_unprivileged_port_start', 'net.ipv4.tcp_syncookies',
        'net.ipv4.ping_group_range', 'net.ipv4.ip_local_reserved_ports',
        'net.ipv4.tcp_keepalive_time', 'net.ipv4.tcp_fin_timeout',
        'net.ipv4.tcp_keepalive_intvl', 'net.ipv4.tcp_keepalive_probes',
        'net.ipv4.tcp_rmem', 'net.ipv4.tcp_wmem',
        'net.ipv4.tcp_slow_start_after_idle', 'net.ipv4.tcp_notsent_lowat'])
      message: "agent Pods may set only the safe sysctls"
      reason: Forbidden
    # Seccomp and AppArmor: the Pod-level profile is never Unconfined, and
    # only the builder may set Unconfined on itself.
    - expression: "object.spec.?securityContext.seccompProfile.type.orValue('') != 'Unconfined'"
      message: "the Pod-level seccomp profile may not be Unconfined"
      reason: Forbidden
    - expression: "object.spec.?securityContext.appArmorProfile.type.orValue('') != 'Unconfined'"
      message: "the Pod-level AppArmor profile may not be Unconfined"
      reason: Forbidden
    - expression: >-
        !object.?metadata.annotations.orValue({}).exists(k,
        k.startsWith('container.apparmor.security.beta.kubernetes.io/')
        && !(object.metadata.annotations[k] == 'runtime/default'
        || object.metadata.annotations[k].startsWith('localhost/')))
      message: "an AppArmor annotation may name only runtime/default or localhost/*"
      reason: Forbidden
    - expression: >-
        variables.others.all(c,
        c.?securityContext.seccompProfile.type.orValue(
        object.spec.?securityContext.seccompProfile.type.orValue(''))
        in ['RuntimeDefault', 'Localhost'])
      message: "seccomp must be RuntimeDefault or Localhost, the pinned builder excepted"
      reason: Forbidden
    - expression: >-
        variables.others.all(c,
        c.?securityContext.appArmorProfile.type.orValue('RuntimeDefault') != 'Unconfined')
      message: "AppArmor may not be Unconfined, the pinned builder excepted"
      reason: Forbidden
    # Capabilities: nothing added except the builder's two.
    - expression: >-
        variables.others.all(c,
        size(c.?securityContext.capabilities.add.orValue([])) == 0)
      message: "no capability may be added, the pinned builder excepted"
      reason: Forbidden
    - expression: >-
        variables.builders.all(c,
        c.?securityContext.capabilities.add.orValue([]).all(x, x in ['SETUID', 'SETGID']))
      message: "the pinned builder may add only SETUID and SETGID"
      reason: Forbidden
    - expression: >-
        variables.all.all(c,
        'ALL' in c.?securityContext.capabilities.drop.orValue([]))
      message: "agent containers must drop ALL capabilities"
      reason: Forbidden
    # Restricted style, for every container except the builder.
    - expression: >-
        variables.others.all(c,
        c.?securityContext.allowPrivilegeEscalation.orValue(true) == false)
      message: "allowPrivilegeEscalation must be false, the pinned builder excepted"
      reason: Forbidden
    # Non-root, for every container including the builder.
    - expression: >-
        variables.all.all(c,
        c.?securityContext.runAsNonRoot.orValue(
        object.spec.?securityContext.runAsNonRoot.orValue(false)))
      message: "every container needs runAsNonRoot true, its own or the Pod's"
      reason: Forbidden
    - expression: >-
        object.spec.?securityContext.runAsUser.orValue(1) != 0
        && variables.all.all(c, c.?securityContext.runAsUser.orValue(1) != 0)
      message: "no container may run as user 0"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p07-09-agent-pods}
spec:
  policyName: p07-09-agent-pods
  validationActions: [Deny, Audit]
  matchResources:
    namespaceSelector:
      matchLabels: {kubernetes.io/metadata.name: p07-09-builds}
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: p07-09-privileged-namespaces}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE"]
        resources: ["namespaces"]
  validations:
    # A namespace that is already privileged may still be updated.
    - expression: >-
        object.metadata.?labels['pod-security.kubernetes.io/enforce'].orValue('') != 'privileged'
        || object.metadata.name == 'p07-09-builds'
        || (oldObject != null
        && oldObject.metadata.?labels['pod-security.kubernetes.io/enforce'].orValue('') == 'privileged')
      message: "only p07-09-builds may be labelled enforce=privileged"
      reason: Forbidden
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: p07-09-privileged-namespaces}
spec:
  policyName: p07-09-privileged-namespaces
  validationActions: [Deny, Audit]
YAML
echo "# before the policy: the privileged namespace admits a privileged hostPath Pod from the controller's ServiceAccount"
each <<'CMD'
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml
CMD
# The probes below need a namespace with no level and one that is already privileged.
# p07-09-old is a probe namespace, but it is still a namespace above restricted, so it
# has a literal label in a manifest and an entry in security/namespace-exceptions.yaml,
# like p07-09-builds. p07-09-other has no level and needs no entry. ns_json builds a
# Namespace with an optional enforce level: here it creates p07-09-other with none, and
# ns_dry sends it with "privileged" to the server as a dry run that the policy must
# refuse, so no namespace above restricted comes from it. Both probe namespaces are
# deleted at the end.
cat >old-ns.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p07-09-old
  labels:
    pod-security.kubernetes.io/enforce: privileged
YAML
ns_json() { jq -nc --arg n "$1" --arg l "$2" --arg k "pod-security.kubernetes.io/enforce" '{apiVersion:"v1", kind:"Namespace", metadata:({name:$n} + (if $l == "" then {} else {labels:{($k):$l}} end))}'; }
ns_dry() { ns_json "$1" "$2" | kubectl apply --dry-run=server -f -; }
echo "# also before it: a Pod that breaks a rule, a namespace with no level and one that is already privileged"
# registry: p07-09-other none
each <<'CMD'
kubectl apply -f legacy.yaml 2>&1 | grep -v '^Warning'
ns_json p07-09-other "" | kubectl create -f -
kubectl create -f old-ns.yaml
CMD
echo "# the policy's builder digest must be the one BUILDKIT pins; if not, nothing is applied"
if grep -qF "'@${BUILDKIT##*@}'" vap.yaml; then echo "the builder digest in vap.yaml equals the one in BUILDKIT"; else echo "the builder digest in vap.yaml differs from BUILDKIT; not applying the policy" >&2; exit 1; fi
echo
each <<'CMD'
kubectl apply -f vap.yaml
CMD
denied() { kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml 2>&1 | grep -q 'denied request'; }
ns_denied() { ns_dry p07-09-new privileged 2>&1 | grep -q 'denied request'; }
# ns_denied waits until the policy refuses a privileged p07-09-new; it is a dry run.
# registry: p07-09-new privileged dry-run
wait_until 60 denied; wait_until 60 ns_denied
echo "# the cluster's copy of the builder digest the policy compares"
each <<'CMD'
kubectl get validatingadmissionpolicy p07-09-agent-pods -o jsonpath='{.spec.variables[0].expression}{"\n"}'
CMD
echo "# after the policy: refused for the same identity, and the builder's own shape still passes"
each <<'CMD'
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml 2>&1 | cut -c1-400
kubectl apply --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f probe-esc.yaml 2>&1 | grep -v '^Warning'
CMD
check "the policy refuses the privileged hostPath Pod" denied

# ---- the probes: server dry runs of one Pod per probe, as the controller's identity ----
BUSY=busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
DIGEST=${BUILDKIT##*@}
H=host.example.test
base_plain() {
  jq -n --arg busy "$BUSY" '{apiVersion:"v1", kind:"Pod", metadata:{name:"x", namespace:"p07-09-builds"},
    spec:{serviceAccountName:"p07-09-agent", automountServiceAccountToken:false,
      securityContext:{runAsNonRoot:true, runAsUser:1000, runAsGroup:1000, seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"app", image:$busy, command:["sleep","600"],
        securityContext:{allowPrivilegeEscalation:false, readOnlyRootFilesystem:true, capabilities:{drop:["ALL"]}}}]}}'
}
# the shape of step 4's probe-esc Pod: the pinned builder with its exceptions
base_builder() {
  jq -n --arg bk "$BUILDKIT" '{apiVersion:"v1", kind:"Pod", metadata:{name:"x", namespace:"p07-09-builds"},
    spec:{restartPolicy:"Never", serviceAccountName:"p07-09-agent", automountServiceAccountToken:false,
      securityContext:{runAsNonRoot:true, runAsUser:1000, runAsGroup:1000, fsGroup:1000, seccompProfile:{type:"RuntimeDefault"}},
      containers:[{name:"buildkit", image:$bk, command:["rootlesskit","sh","-c","id -u; cat /proc/self/uid_map"],
        env:[{name:"XDG_RUNTIME_DIR", value:"/run/user/1000"}],
        securityContext:{allowPrivilegeEscalation:true, readOnlyRootFilesystem:true,
          capabilities:{drop:["ALL"], add:["SETUID","SETGID"]},
          seccompProfile:{type:"Unconfined"}, appArmorProfile:{type:"Unconfined"}},
        volumeMounts:[{name:"tmp", mountPath:"/tmp"}, {name:"run", mountPath:"/run/user/1000"}, {name:"home", mountPath:"/home/user/.local/tmp"}]}],
      volumes:[{name:"tmp", emptyDir:{}}, {name:"run", emptyDir:{}}, {name:"home", emptyDir:{}}]}}'
}
# the agent Pod of build 1, as the Jenkins plugin made it, minus what only a running Pod has
base_agent() {
  jq '{apiVersion:"v1", kind:"Pod", metadata:{name:"x", namespace:"p07-09-builds", labels:.metadata.labels}, spec:(.spec | del(.nodeName))}' agent-1.json
}
# what the API server said: "admitted", or "denied: " and the policy's message
observe() {
  local out=$1 msg
  out=$(printf '%s\n' "$out" | grep -v '^Warning')
  if printf '%s' "$out" | grep -q 'denied request:'; then
    msg=$(printf '%s' "$out" | grep 'denied request:' | head -1 | sed 's/.*denied request: //')
    echo "denied: $msg"
  elif printf '%s' "$out" | grep -qE '\((server )?dry run\)|^pod/[a-z0-9-]+ patched$'; then
    echo "admitted"
  else
    echo "other: $(printf '%s' "$out" | head -1 | cut -c1-150)"
  fi
}
# record NAME WHY OBSERVED: WHY is "admitted" or a fragment of the message the
# denial must carry, so a probe cannot pass because an earlier rule refused it
N=0 MET=0 MISS=""
record() {
  local want ok=no
  N=$((N+1))
  case "$2" in admitted) want=admitted ;; *) want=denied ;; esac
  case "$3" in
    admitted) [ "$2" = admitted ] && ok=yes ;;
    "denied: "*"$2"*) [ "$2" != admitted ] && ok=yes ;;
  esac
  printf '%-31s %-9s %s\n' "$1" "$want" "$(printf '%s' "$3" | cut -c1-72)"
  [ $ok = yes ] && MET=$((MET+1)) || MISS="$MISS $1"
}
probe() { # NAME WHY BASE JQ-FILTER: a server dry run of one Pod, created by the controller's ServiceAccount
  local out
  out=$("base_$3" | jq --arg n "$1" --arg busy "$BUSY" --arg bk "$BUILDKIT" --arg dg "$DIGEST" "($4) | .metadata.name = \$n" | kubectl create --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f - 2>&1)
  record "$1" "$2" "$(observe "$out")"
}
# an ephemeral container in the restricted shape the policy admits; the filter changes it
eph_json() {
  jq -nc --arg busy "$BUSY" --arg bk "$BUILDKIT" "{name:\"dbg\", image:\$busy, securityContext:{allowPrivilegeEscalation:false, runAsNonRoot:true, runAsUser:1000, seccompProfile:{type:\"RuntimeDefault\"}, capabilities:{drop:[\"ALL\"]}}} | ($1) | {spec:{ephemeralContainers:[.]}}"
}
probe_eph() { # NAME WHY TARGET JQ-FILTER: add an ephemeral container to a running Pod through the subresource
  local out
  out=$(kubectl -n $NSB patch pod "$3" --subresource=ephemeralcontainers --dry-run=server -p "$(eph_json "$4")" 2>&1)
  record "$1" "$2" "$(observe "$out")"
}
probe_cmd() { # NAME WHY COMMAND...: any other dry run
  local n=$1 w=$2 out; shift 2
  out=$("$@" 2>&1)
  record "$n" "$w" "$(observe "$out")"
}

echo "# two real Pods that meet every rule, created by the controller's identity, so the ephemeral and update probes have a target"
base_plain | jq '.metadata.name="target" | .spec.containers[0].command=["sleep","3600"]' >target.json
# the second target has seccomp and runAsNonRoot on its container only, not on the Pod
base_plain | jq '.metadata.name="target2" | .spec.containers[0].command=["sleep","3600"]
  | del(.spec.securityContext.seccompProfile, .spec.securityContext.runAsNonRoot)
  | .spec.containers[0].securityContext += {seccompProfile:{type:"RuntimeDefault"}, runAsNonRoot:true}' >target2.json
each <<'CMD'
kubectl create --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f target.json
kubectl create --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f target2.json
kubectl -n p07-09-builds wait --for=condition=Ready pod/target pod/target2 --timeout=150s
CMD

echo "# the probes: name, expected, observed. Server dry runs as the controller's identity (patches and labels as the cluster admin: the policy does not look at who asks)."
echo "# A denial must carry the message of the rule it tests, or the probe counts as a miss."
printf '%-31s %-9s %s\n' name expected observed
echo "# the shapes the policy must admit"
probe plain-restricted             admitted plain   '.'
probe builder-probe-esc            admitted builder '.'
probe builder-noesc                admitted builder '.spec.containers[0].securityContext.allowPrivilegeEscalation=false'
probe agent-pod-of-build-1         admitted agent   '.'
probe seccomp-on-container-only    admitted plain   'del(.spec.securityContext.seccompProfile) | .spec.containers[0].securityContext.seccompProfile={type:"RuntimeDefault"}'
probe nonroot-on-container-only    admitted plain   'del(.spec.securityContext.runAsNonRoot) | .spec.containers[0].securityContext.runAsNonRoot=true'
probe seccomp-localhost            admitted plain   '.spec.containers[0].securityContext.seccompProfile={type:"Localhost", localhostProfile:"p.json"}'
probe apparmor-localhost-pod       admitted plain   '.spec.securityContext.appArmorProfile={type:"Localhost", localhostProfile:"p"}'
probe apparmor-localhost-container admitted plain   '.spec.containers[0].securityContext.appArmorProfile={type:"Localhost", localhostProfile:"p"}'
probe apparmor-annotation-runtime  admitted plain   '.metadata.annotations={"container.apparmor.security.beta.kubernetes.io/app":"runtime/default"}'
probe apparmor-annotation-localhost admitted plain  '.metadata.annotations={"container.apparmor.security.beta.kubernetes.io/app":"localhost/foo"}'
probe selinux-container-t          admitted plain   '.spec.securityContext.seLinuxOptions={type:"container_t", level:"s0:c1,c2"}'
probe safe-sysctl                  admitted plain   '.spec.securityContext.sysctls=[{name:"net.ipv4.ip_unprivileged_port_start", value:"0"}]'
probe ports-probes-hooks-no-host   admitted plain   '.spec.containers[0] += {ports:[{containerPort:8080}], livenessProbe:{httpGet:{port:8080}}, readinessProbe:{exec:{command:["true"]}}, startupProbe:{grpc:{port:9090}}, lifecycle:{postStart:{exec:{command:["true"]}}, preStop:{httpGet:{path:"/stop", port:8080}}}}'
probe init-sidecar-always          admitted plain   '.spec.initContainers=[{name:"side", image:$busy, command:["sleep","600"], restartPolicy:"Always", securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}}}]'
probe builder-duplicate-caps       admitted builder '.spec.containers[0].securityContext.capabilities.add=["SETUID","SETUID","SETGID"]'
probe builder-mirrored-host        admitted builder '.spec.containers[0].image="registry.example.test/mirror/buildkit:v0.35.2-rootless@"+$dg'
probe_eph ephemeral-restricted     admitted target  '.'
probe_eph ephemeral-inherits-pod   admitted target  'del(.securityContext.runAsNonRoot, .securityContext.runAsUser, .securityContext.seccompProfile)'
probe_eph ephemeral-container-only admitted target2 '.'
probe_cmd update-label-on-running-pod admitted kubectl -n $NSB label pod target probe=update --dry-run=server
# registry: p07-09-new none dry-run
probe_cmd ns-create-unlabelled     admitted ns_dry p07-09-new ""
probe_cmd ns-relabel-builds        admitted kubectl label ns $NSB probe=1 --dry-run=server
probe_cmd ns-update-old-privileged admitted kubectl label ns p07-09-old probe=1 --dry-run=server
echo "# the lab's own evil Pod, and the old name-based exceptions"
probe_cmd evil-from-the-lab        "host network" kubectl create --dry-run=server --as=system:serviceaccount:p07-09-jenkins:j-jenkins -f evil.yaml
probe impostor-name-seccomp        "seccomp must be" plain   '.spec.containers[0].name="buildkit" | .spec.containers[0].securityContext.seccompProfile={type:"Unconfined"}'
probe impostor-name-apparmor       "AppArmor may not be Unconfined" plain '.spec.containers[0].name="buildkit" | .spec.containers[0].securityContext.appArmorProfile={type:"Unconfined"}'
probe impostor-name-caps           "no capability may be added" plain '.spec.containers[0].name="buildkit" | .spec.containers[0].securityContext.capabilities.add=["SETUID","SETGID"]'
probe impostor-name-escalation     "allowPrivilegeEscalation must be false" plain '.spec.containers[0].name="buildkit" | .spec.containers[0].securityContext.allowPrivilegeEscalation=true'
probe impostor-full-builder-shape  "seccomp must be" builder '.spec.containers[0].image=$busy'
probe impostor-other-digest        "seccomp must be" builder '.spec.containers[0].image="moby/buildkit:v0.35.2-rootless@sha256:0000000000000000000000000000000000000000000000000000000000000000"'
probe impostor-tag-without-digest  "seccomp must be" builder '.spec.containers[0].image="moby/buildkit:v0.35.2-rootless"'
probe pinned-image-other-name      "seccomp must be" builder '.spec.containers[0].name="builder"'
probe pinned-other-name-caps       "no capability may be added" builder '.spec.containers[0].name="builder" | .spec.containers[0].securityContext |= (.seccompProfile={type:"RuntimeDefault"} | .allowPrivilegeEscalation=false | del(.appArmorProfile))'
probe pinned-image-in-init         "seccomp must be" plain '.spec.initContainers=[{name:"buildkit", image:$bk, command:["true"], securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}, seccompProfile:{type:"Unconfined"}}}]'
probe pinned-in-init-caps          "no capability may be added" plain '.spec.initContainers=[{name:"buildkit", image:$bk, command:["true"], securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"], add:["SETUID"]}, seccompProfile:{type:"RuntimeDefault"}}}]'
echo "# Pod-level fields"
probe podlevel-seccomp-unconfined  "Pod-level seccomp" plain   '.spec.securityContext.seccompProfile={type:"Unconfined"}'
probe podlevel-seccomp-unconf-bldr "Pod-level seccomp" builder '.spec.securityContext.seccompProfile={type:"Unconfined"}'
probe podlevel-apparmor-unconfined "Pod-level AppArmor" plain  '.spec.securityContext.appArmorProfile={type:"Unconfined"}'
probe hostnetwork                  "host network" plain '.spec.hostNetwork=true'
probe hostpid                      "host PID" plain '.spec.hostPID=true'
probe hostipc                      "host IPC" plain '.spec.hostIPC=true'
probe hostpath-volume              "mount host paths" plain '.spec.volumes=[{name:"h", hostPath:{path:"/"}}] | .spec.containers[0].volumeMounts=[{name:"h", mountPath:"/h"}]'
probe unsafe-sysctl                "safe sysctls" plain '.spec.securityContext.sysctls=[{name:"kernel.msgmax", value:"65536"}]'
probe selinux-custom-type          "SELinux" plain '.spec.securityContext.seLinuxOptions={type:"spc_t"}'
probe selinux-pod-user             "SELinux" plain '.spec.securityContext.seLinuxOptions={user:"system_u"}'
probe selinux-container-type       "SELinux" plain '.spec.containers[0].securityContext.seLinuxOptions={type:"spc_t"}'
probe selinux-container-role       "SELinux" plain '.spec.containers[0].securityContext.seLinuxOptions={role:"sysadm_r"}'
probe selinux-init-type            "SELinux" plain '.spec.initContainers=[{name:"i", image:$busy, command:["true"], securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}, seLinuxOptions:{type:"spc_t"}}}]'
probe podlevel-runasuser-0         "user 0" plain '.spec.securityContext.runAsUser=0'
probe podlevel-no-runasnonroot     "runAsNonRoot true" plain '.spec.securityContext.runAsNonRoot=null'
probe apparmor-annotation-uncnfd   "AppArmor annotation" plain '.metadata.annotations={"container.apparmor.security.beta.kubernetes.io/app":"unconfined"}'
echo "# container-level fields"
probe hostport                     "host ports" plain '.spec.containers[0].ports=[{containerPort:8080, hostPort:8080}]'
probe hostport-init                "host ports" plain '.spec.initContainers=[{name:"i", image:$busy, securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}}, ports:[{containerPort:80, hostPort:80}]}]'
probe apparmor-field-unconfined    "AppArmor may not be Unconfined" plain '.spec.containers[0].securityContext.appArmorProfile={type:"Unconfined"}'
probe procmount-unmasked           "unmask /proc" plain '.spec.hostUsers=false | .spec.containers[0].securityContext.procMount="Unmasked"'
probe plain-privileged             "may not be privileged" plain '.spec.containers[0].securityContext |= (.privileged=true | .allowPrivilegeEscalation=true)'
probe plain-add-sys-admin          "no capability may be added" plain '.spec.containers[0].securityContext.capabilities.add=["SYS_ADMIN"]'
probe plain-add-net-bind-service   "no capability may be added" plain '.spec.containers[0].securityContext.capabilities.add=["NET_BIND_SERVICE"]'
probe plain-escalation-true        "allowPrivilegeEscalation must be false" plain '.spec.containers[0].securityContext.allowPrivilegeEscalation=true'
probe plain-escalation-unset       "allowPrivilegeEscalation must be false" plain 'del(.spec.containers[0].securityContext.allowPrivilegeEscalation)'
probe plain-not-dropping-all       "drop ALL" plain '.spec.containers[0].securityContext.capabilities.drop=["NET_RAW"]'
probe plain-runasuser-0            "user 0" plain '.spec.containers[0].securityContext.runAsUser=0'
probe plain-runasnonroot-false     "runAsNonRoot true" plain '.spec.containers[0].securityContext.runAsNonRoot=false'
probe plain-seccomp-unset          "seccomp must be" plain 'del(.spec.securityContext.seccompProfile)'
probe windows-hostprocess          "HostProcess" plain '.spec.os={name:"windows"} | .spec.hostNetwork=true | (.spec.securityContext, .spec.containers[0].securityContext) = {windowsOptions:{hostProcess:true, runAsUserName:"NT AUTHORITY\\SYSTEM"}}'
probe hostprocess-container-only   "HostProcess" plain '.spec.os={name:"windows"} | .spec.hostNetwork=true | .spec.securityContext={} | .spec.containers[0].securityContext={windowsOptions:{hostProcess:true, runAsUserName:"NT AUTHORITY\\SYSTEM"}}'
probe hostprocess-pod-only         "HostProcess" plain '.spec.os={name:"windows"} | .spec.hostNetwork=true | .spec.securityContext={windowsOptions:{hostProcess:true, runAsUserName:"NT AUTHORITY\\SYSTEM"}} | .spec.containers[0].securityContext={}'
probe liveness-probe-host          "host in a probe" plain '.spec.containers[0].livenessProbe={httpGet:{host:"'$H'", port:8080}}'
probe startup-probe-host           "host in a probe" plain '.spec.containers[0].startupProbe={httpGet:{host:"'$H'", port:80}}'
probe prestop-hook-host            "host in a probe" plain '.spec.containers[0].lifecycle={preStop:{httpGet:{host:"'$H'", port:80}}}'
probe poststart-hook-tcp-host      "host in a probe" plain '.spec.containers[0].lifecycle={postStart:{tcpSocket:{host:"'$H'", port:80}}}'
probe init-sidecar-readiness-host  "host in a probe" plain '.spec.initContainers=[{name:"side", image:$busy, command:["sleep","600"], restartPolicy:"Always", securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}}, readinessProbe:{tcpSocket:{host:"'$H'", port:80}}}]'
echo "# the builder may do less than its name suggests"
probe builder-add-chown            "may add only SETUID and SETGID" builder '.spec.containers[0].securityContext.capabilities.add=["SETUID","SETGID","CHOWN"]'
probe builder-add-sys-admin        "may add only SETUID and SETGID" builder '.spec.containers[0].securityContext.capabilities.add=["SETUID","SYS_ADMIN"]'
probe builder-privileged           "may not be privileged" builder '.spec.containers[0].securityContext.privileged=true'
probe builder-runasuser-0          "user 0" builder '.spec.containers[0].securityContext.runAsUser=0'
probe builder-no-runasnonroot      "runAsNonRoot true" builder '.spec.securityContext.runAsNonRoot=null'
probe builder-not-dropping-all     "drop ALL" builder '.spec.containers[0].securityContext.capabilities.drop=[]'
probe builder-hostpid              "host PID" builder '.spec.hostPID=true'
probe builder-plus-plain-sidecar   "seccomp must be" builder '.spec.containers += [{name:"side", image:$busy, securityContext:{allowPrivilegeEscalation:false, capabilities:{drop:["ALL"]}, seccompProfile:{type:"Unconfined"}}}]'
echo "# init containers and ephemeral containers (patched as the cluster admin: the policy does not look at who asks)"
probe init-privileged              "may not be privileged" plain '.spec.initContainers=[{name:"init", image:$busy, command:["true"], securityContext:{privileged:true}}]'
probe_eph ephemeral-privileged     "may not be privileged" target '.securityContext={privileged:true}'
probe_eph ephemeral-named-buildkit "seccomp must be" target '.name="buildkit" | .image=$bk | .securityContext |= (.allowPrivilegeEscalation=true | .capabilities.add=["SETUID","SETGID"] | .seccompProfile={type:"Unconfined"})'
probe_eph ephemeral-buildkit-caps  "no capability may be added" target '.name="buildkit" | .image=$bk | .securityContext.capabilities.add=["SETUID"]'
probe_eph ephemeral-no-security    "drop ALL" target '{name:"dbg", image:$busy}'
probe_eph ephemeral-seccomp-unconf "seccomp must be" target '.securityContext.seccompProfile={type:"Unconfined"}'
probe_eph ephemeral-apparmor-unconf "AppArmor may not be Unconfined" target '.securityContext.appArmorProfile={type:"Unconfined"}'
probe_eph ephemeral-runasuser-0    "user 0" target '.securityContext.runAsUser=0'
probe_eph ephemeral-nonroot-false  "runAsNonRoot true" target '.securityContext.runAsNonRoot=false'
probe_eph ephemeral-selinux-type   "SELinux" target '.securityContext.seLinuxOptions={type:"spc_t"}'
probe_eph ephemeral-add-sys-ptrace "no capability may be added" target '.securityContext.capabilities.add=["SYS_PTRACE"]'
probe_eph ephemeral-no-seccomp-c   "seccomp must be" target2 'del(.securityContext.seccompProfile, .securityContext.runAsNonRoot)'
probe_eph ephemeral-no-nonroot-c   "runAsNonRoot true" target2 'del(.securityContext.runAsNonRoot)'
echo "# a Pod that predates the policy"
probe_cmd update-label-on-old-violator "host PID" kubectl -n $NSB label pod legacy probe=update --dry-run=server
probe_cmd delete-of-old-violator   admitted kubectl -n $NSB delete pod legacy --dry-run=server
echo "# the namespaces policy"
# registry: p07-09-new privileged dry-run
probe_cmd ns-create-privileged     "only p07-09-builds" ns_dry p07-09-new privileged
# registry: p07-09-other privileged dry-run
probe_cmd ns-label-other-privileged "only p07-09-builds" ns_dry p07-09-other privileged
echo "# what the policy does not look at: the pinned image with any command, a node name, a priority class, group 0, any token audience"
probe limit-builder-command        admitted builder '.spec.containers[0].command=["sh","-c","id; sleep 1"]'
probe limit-nodename               admitted plain   '.spec.nodeName="any-node-name"'
probe limit-priority-class         admitted plain   '.spec.priorityClassName="system-node-critical"'
probe limit-group-0                admitted plain   '.spec.securityContext.runAsGroup=0'
probe limit-projected-token        admitted plain   '.spec.volumes=[{name:"tok", projected:{sources:[{serviceAccountToken:{audience:"https://api.example.test", path:"t"}}]}}] | .spec.containers[0].volumeMounts=[{name:"tok", mountPath:"/tok"}]'
echo
left=$(kubectl -n $NSB get pod target target2 -o jsonpath='{.items[*].spec.ephemeralContainers}' 2>/dev/null)
check "the ephemeral container probes left no ephemeral container on the Pods" test -z "$left"
echo "# the namespace name label cannot be forged: relabelling another namespace with the builds name changes nothing"
each <<'CMD'
kubectl label ns p07-09-other kubernetes.io/metadata.name=p07-09-builds --overwrite
kubectl get ns p07-09-other -o jsonpath='{.metadata.labels.kubernetes\.io/metadata\.name}{"\n"}'
CMD
check "the namespace name label is still the namespace's own" [ "$(kubectl get ns p07-09-other -o jsonpath='{.metadata.labels.kubernetes\.io/metadata\.name}')" = p07-09-other ]
echo "probes: $N; matched, message included: $MET"
# no probe missed, none was skipped (103 are written above), and each one matched
probes_ok() { [ -z "$MISS" ] && [ "$N" -ge 103 ] && [ "$N" = "$MET" ]; }
check "every probe matched its expectation (misses:${MISS:- none})" probes_ok

echo "# the probe Pods are removed, then a second build: its agent Pod is created with the policy in force"
each <<'CMD'
kubectl -n p07-09-builds delete pod legacy target target2 --now --wait=true
CMD
wait_until 90 no_pods $NSB
jpost "$J/job/catalog-ci/build" -o /dev/null -w 'trigger: HTTP %{http_code}\n'
echo
wait_until 120 build_n 2
watch_build 2
echo
jcurl "$J/job/catalog-ci/2/consoleText" >console2.txt 2>/dev/null
each <<'CMD'
grep -E 'checked out|ok[[:space:]]+github|built: sha256|registry says|Finished:' console2.txt | cut -c1-150
CMD
if [ "$BUILD_RESULT" != SUCCESS ]; then echo "--- the end of the build log"; tail -40 console2.txt | cut -c1-200; fi
echo "# the agent Pod of build 2, as the API server stored it: the fields the policy reads"
each <<'CMD'
jq -r 'def v(x; d): x | if . == null then d else . end; "Pod: hostNetwork=\(v(.spec.hostNetwork; false)) hostPID=\(v(.spec.hostPID; false)) hostIPC=\(v(.spec.hostIPC; false)) seccomp=\(v(.spec.securityContext.seccompProfile.type; "unset")) runAsNonRoot=\(v(.spec.securityContext.runAsNonRoot; "unset")) hostPath volumes=\([.spec.volumes[]? | select(.hostPath)] | length)", (.spec.containers[] | "\(.name): image=\(.image | split("@")[1][0:19])... seccomp=\(v(.securityContext.seccompProfile.type; "Pod")) apparmor=\(v(.securityContext.appArmorProfile.type; "none")) escalation=\(v(.securityContext.allowPrivilegeEscalation; "unset")) runAsNonRoot=\(v(.securityContext.runAsNonRoot; "Pod")) drop=\(v(.securityContext.capabilities.drop; []) | join(",")) add=\(v(.securityContext.capabilities.add; []) | join(",") | if . == "" then "none" else . end)")' agent-2.json
CMD
podts=$(jq -r .metadata.creationTimestamp agent-2.json)
bindts=$(kubectl get validatingadmissionpolicybinding p07-09-agent-pods -o jsonpath='{.metadata.creationTimestamp}')
echo "agent Pod of build 2 created: $podts; policy binding created: $bindts"
check "build 2 succeeded" [ "$BUILD_RESULT" = SUCCESS ]
check "the agent Pod of build 2 was created after the policy" [ "$podts" '>' "$bindts" ]
wait_until 90 no_pods $NSB
each <<'CMD'
kubectl -n p07-09-builds get pods
curl -s -u "ci-pusher:$(cat password.txt)" http://127.0.0.1:15000/v2/bookstore/catalog/tags/list
CMD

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
