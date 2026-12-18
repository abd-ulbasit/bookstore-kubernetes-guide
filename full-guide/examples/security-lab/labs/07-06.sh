#!/usr/bin/env bash
# Chapter 07.06: Flux in practice. Tier A (kind, one node).
#
# Run this ONLY against a kind cluster you own: the kubectl context must start
# with kind-, and the cluster must hold no Flux custom resource definitions and
# no p07-06-* namespace (the preflight refuses, exit 2, because the lab installs
# Flux and removes its definitions at the end). Needs docker (a local engine),
# git, curl, jq, openssl, helm and kubectl on a linux or macOS host. No cloud
# account and no credential is used: the Git server (Gitea), the OCI registry
# and an event sink run in the cluster, and every secret is generated here and
# thrown away. Downloaded binaries (flux, cosign, sops, age) are pinned to a
# release and checked against the SHA-256 that the release publishes. Images are
# pinned by digest.
#
# What it shows, in this order:
#   1  the tools, and the cluster the lab refuses to run without
#   2  nine namespaces labelled restricted, a registry and Gitea in them
#   3  Flux 2.10.2 installed from its CLI, images pinned by digest, with the
#      tenancy lockdown flags (--no-cross-namespace-refs, --default-service-account)
#   4  an OCI artifact pushed, signed with cosign, verified, reconciled, with a
#      Kustomization dependsOn chain, a manual edit reverted (drift correction),
#      a new version pruning an object, and an unsigned version refused
#   5  a chart in the registry installed by a HelmRelease: drift detection, an
#      upgrade that fails and is rolled back, then a fixed version that lands
#   6  Gitea as a Git source, a SOPS (age) encrypted Secret decrypted by
#      kustomize-controller, and image automation committing a tag and digest
#   7  notifications: a Provider, an Alert and a Receiver that triggers a pull
#   8  a tenant under its own ServiceAccount, and the refusals the lockdown gives
#   9  the footprint, and cleanup
#
# It creates nine namespaces named p07-06-*, all labelled restricted, plus the
# Flux definitions and cluster roles, which it removes. No lab workload is
# privileged. Deliberate failing steps are labelled "deliberate" in their line.
# Docker is used only to read the memory of the kind node container. The kind
# cluster is disposable: if the lab made its own, it would set etcd
# unsafe-no-fsync; the harness cluster does so too. Nothing reaches a cloud.
set +e

# run prints the command, then its output. Output is passed through one sed that
# turns "chart@1.2.3" into "chart 1.2.3": the evidence gate reads that as an email.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1 </dev/null | sed -E 's/([A-Za-z][A-Za-z0-9-]*)@([0-9]+\.[0-9]+\.[0-9]+)/\1 \2/g'; echo; }
# wait_until SECONDS CMD...: poll every 3 seconds, print how long it took.
wait_until() {
  local limit=$1 t0=$SECONDS; shift
  until eval "$*" >/dev/null 2>&1; do
    [ $((SECONDS-t0)) -ge "$limit" ] && { echo "gave up after ${limit}s waiting for: $*"; return 1; }
    sleep 3
  done
  echo "done after about $((SECONDS-t0)) second(s)"
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/security-lab/kind/cluster-restricted-default.yaml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
for t in git curl jq openssl helm kubectl; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

CTX=$(kubectl config current-context 2>/dev/null)
case "$CTX" in kind-*) ;; *) echo "refusing to run: context '$CTX' does not start with kind-" >&2; exit 2 ;; esac
if kubectl get crd 2>/dev/null | grep -q 'fluxcd.io'; then echo "refusing to run: Flux definitions exist in this cluster" >&2; exit 2; fi
if kubectl get ns 2>/dev/null | grep -q '^p07-06-'; then echo "refusing to run: a p07-06 namespace exists" >&2; exit 2; fi

# ---- pins ----
FNS=p07-06-flux
NAMESPACES="p07-06-flux p07-06-registry p07-06-git p07-06-notify p07-06-app p07-06-helm p07-06-auto p07-06-tenant-a p07-06-tenant-b"
FLUX_V=2.10.2 COSIGN_V=3.1.7 SOPS_V=3.13.3 AGE_V=1.4.0
REG_IMG=ghcr.io/distribution/distribution:3.1.4@sha256:94008c394651b45f139c049c66cb4cdeb419b58bbc209af22d89165896a3813f
GITEA_IMG=docker.io/gitea/gitea:28.5.0-rootless@sha256:90653821ae0010ec43d8cc186521dc4a967f24c48b28cece3200468e5409da06
BUSYBOX=docker.io/library/busybox:1.36.1@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
BUSYBOX_OLD=docker.io/library/busybox:1.36.0@sha256:9e2bbca079387d7965c3a9cee6d0c53f4f4e63ff7637877a83c4c05f2a666112
RIN=registry.p07-06-registry.svc.cluster.local:5000
GIN=gitea.p07-06-git.svc.cluster.local:3000
PF_REG=5055 PF_GIT=3055 PF_HOOK=9392
# The lab port-forwards to fixed local ports. Stop if one is taken, so a registry
# or Git server that is already listening there is never written to.
for p in $PF_REG $PF_GIT $PF_HOOK; do
  (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null && { echo "refusing to run: local port $p is in use" >&2; exit 2; }
done

OS=$(uname -s | tr A-Z a-z); ARCH=$(uname -m)
case "$OS-$ARCH" in
  linux-x86_64)  P=linux-amd64;  PD=linux_amd64
    S_FLUX=bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544
    S_COSIGN=51c91de4d1a42872db0067b48518175e8cb08f6c1d53c21bdc8cb1c552f53afe
    S_SOPS=e5bec3346a873ae91d871550f3e698c1aad962aff462a080e40f25fde17fef6b
    S_AGE=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd ;;
  darwin-arm64)  P=darwin-arm64; PD=darwin_arm64
    S_FLUX=2528aa7412f54b4db95526ced887439d4900487b65ffecd772d08d6cf9016ca1
    S_COSIGN=b631fe3891235e5359c0564b789b958862b36cb16ef476954caac7e57c150522
    S_SOPS=b97c0d434aab577dc40310e8d22ff9e45eef4c80638ab978daae9b4681c59286
    S_AGE=4df1e454ac5385da12332df159e74c1c834cd59aac80dc084d0dcac3a9ce4876 ;;
  *) echo "this lab pins tools for linux-amd64 and darwin-arm64 only, not $OS-$ARCH" >&2; exit 2 ;;
esac

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin dl
export PATH="$work/bin:$PATH"
PIDS=""
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d" " -f1; else shasum -a 256 "$1" | cut -d" " -f1; fi; }
# get URL FILE SHA256: download, then stop the lab unless the digest matches.
get() {
  curl -fsSL -o "$2" "$1" || { echo "download failed: $1" >&2; exit 2; }
  [ "$(sha "$2")" = "$3" ] || { echo "SHA-256 mismatch for $2" >&2; exit 2; }
}
tarsha() { tar -cf - "$1" | { sha1sum 2>/dev/null || shasum; } | cut -d" " -f1; }
pf() { kubectl -n "$1" port-forward "$2" "$3:$4" >/dev/null 2>&1 & PIDS="$PIDS $!"; }

NODE=""
TORN=0
# teardown: the Kustomizations and HelmReleases go first, so prune and Helm remove
# what they applied; then Flux, the definitions and the namespaces.
teardown() {
  [ "$TORN" = 1 ] && return; TORN=1
  kill $PIDS $SAMPLER 2>/dev/null
  kubectl -n p07-06-tenant-a delete kustomization --all --timeout=150s
  kubectl -n $FNS delete kustomization,helmrelease --all --timeout=150s
  kubectl -n $FNS delete helmrepository,ocirepository,gitrepository,imageupdateautomation,imagepolicy,imagerepository,alert,provider,receiver --all --timeout=60s
  flux uninstall --namespace=$FNS --silent
  kubectl delete ns $NAMESPACES --ignore-not-found --timeout=180s
}
cleanup() { teardown >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT

echo '## step 1: pinned tools, checked against the SHA-256 each release publishes'
base_flux=https://github.com/fluxcd/flux2/releases/download/v$FLUX_V
get $base_flux/flux_${FLUX_V}_$PD.tar.gz dl/flux.tgz $S_FLUX
get https://github.com/sigstore/cosign/releases/download/v$COSIGN_V/cosign-$P bin/cosign $S_COSIGN
get https://github.com/getsops/sops/releases/download/v$SOPS_V/sops-v$SOPS_V.${P/-/.} bin/sops $S_SOPS
get https://github.com/FiloSottile/age/releases/download/v$AGE_V/age-v$AGE_V-$P.tar.gz dl/age.tgz $S_AGE
tar xzf dl/flux.tgz -C bin flux && tar xzf dl/age.tgz -C dl && cp dl/age/age dl/age/age-keygen bin/ && chmod +x bin/*
run <<'CMD'
flux --version; cosign version 2>&1 | grep GitVersion; sops --version 2>&1 | head -1; age --version; helm version --short; kubectl version --client | head -1
CMD
echo "kubectl context: $CTX"
echo

# Memory sampler: the node container's memory, every 10 seconds, to a file.
NODE=$(docker ps --filter "label=io.x-k8s.kind.cluster=${CTX#kind-}" --format '{{.Names}}' | head -1)
mem_mib() { docker stats --no-stream --format '{{.MemUsage}}' "$NODE" 2>/dev/null | awk '{v=$1; if (v ~ /GiB/) {sub(/GiB/,"",v); v*=1024} else {sub(/MiB/,"",v)} printf "%d\n", v}'; }
BASE_MIB=$(mem_mib)
( while sleep 10; do mem_mib >> "$work/mem.txt"; done ) & SAMPLER=$!

echo '## step 2: eight namespaces at restricted (Flux makes the ninth), then a registry and Gitea (script-only manifests)'
for n in ${NAMESPACES#p07-06-flux }; do
  kubectl create ns $n >/dev/null && kubectl label ns $n pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted >/dev/null
done
# default-deny for the namespaces that only run Flux-applied workloads
for n in p07-06-helm p07-06-auto; do
kubectl apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $n}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
YAML
done
# allow-flux: a service namespace accepts traffic from the Flux namespace only
for pair in registry:5000 git:3000 notify:8080; do
n=p07-06-${pair%%:*}; port=${pair##*:}
kubectl apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: $n}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-flux, namespace: $n}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $FNS}}}]
      ports: [{port: $port}]
YAML
done
POD='      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}'
CSC='securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}'
kubectl apply -f - >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: registry, namespace: p07-06-registry}
spec:
  replicas: 1
  selector: {matchLabels: {app: registry}}
  template:
    metadata: {labels: {app: registry}}
    spec:
$POD
      containers:
        - name: registry
          image: $REG_IMG # 3.1.4
          $CSC
          ports: [{containerPort: 5000}]
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
          readinessProbe: {httpGet: {path: /v2/, port: 5000}}
          volumeMounts: [{name: data, mountPath: /var/lib/registry}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: registry, namespace: p07-06-registry}
spec: {selector: {app: registry}, ports: [{port: 5000}]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: gitea, namespace: p07-06-git}
spec:
  replicas: 1
  selector: {matchLabels: {app: gitea}}
  template:
    metadata: {labels: {app: gitea}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: gitea
          image: $GITEA_IMG # 28.5.0-rootless
          $CSC
          env:
            - {name: GITEA__database__DB_TYPE, value: sqlite3}
            - {name: GITEA__security__INSTALL_LOCK, value: "true"}
            - {name: GITEA__server__DISABLE_SSH, value: "true"}
            - {name: GITEA__server__ROOT_URL, value: "http://$GIN/"}
            - {name: GITEA__service__DISABLE_REGISTRATION, value: "true"}
            - {name: GITEA__log__MODE, value: console}
          ports: [{containerPort: 3000}]
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
          readinessProbe: {httpGet: {path: /api/healthz, port: 3000}, periodSeconds: 5}
          volumeMounts:
            - {name: data, mountPath: /var/lib/gitea}
            - {name: conf, mountPath: /etc/gitea}
            - {name: tmp, mountPath: /tmp}
      volumes: [{name: data, emptyDir: {}}, {name: conf, emptyDir: {}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: gitea, namespace: p07-06-git}
spec: {selector: {app: gitea}, ports: [{port: 3000}]}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: sink-cgi, namespace: p07-06-notify}
data:
  sink: |
    #!/bin/sh
    printf 'Content-Type: text/plain\r\n\r\n'
    head -c "\$CONTENT_LENGTH" >> /tmp/events.log; echo >> /tmp/events.log
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: sink, namespace: p07-06-notify}
spec:
  replicas: 1
  selector: {matchLabels: {app: sink}}
  template:
    metadata: {labels: {app: sink}}
    spec:
$POD
      containers:
        - name: sink
          image: $BUSYBOX # 1.36.1
          command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
          $CSC
          ports: [{containerPort: 8080}]
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
          volumeMounts: [{name: cgi, mountPath: /www/cgi-bin}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: cgi, configMap: {name: sink-cgi, defaultMode: 0555}}, {name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: sink, namespace: p07-06-notify}
spec: {selector: {app: sink}, ports: [{port: 8080}]}
YAML
run <<'CMD'
kubectl -n p07-06-registry rollout status deploy/registry --timeout=240s; kubectl -n p07-06-git rollout status deploy/gitea --timeout=300s; kubectl -n p07-06-notify rollout status deploy/sink --timeout=120s
CMD

echo '## step 3: install Flux 2.10.2 with the lockdown flags, every image pinned by digest'
DIGESTS="
source-controller sha256:bd319b86a104e1e9ead3b72031f6c34effb667d05392e5ac6dda2b3ada53637d
kustomize-controller sha256:1602681c9415de22d3dd9164b9e12713716e82856e1010c383b5f6dd3d5ccf4d
helm-controller sha256:c242ddc0cc273b3c9c40081e67245c5f3e943f24276792938a3185418f9d4ebd
notification-controller sha256:74d21c931e072ab5ec8880f4b83a1cc3d243e530b20633183deea125a1069098
image-reflector-controller sha256:2b9bc474a0f806353e2367fad5cb1e05962c8c8f697979201446aa612b4cc532
image-automation-controller sha256:63408d2ee35a1203d744561d8944dffed3d2c29c9dc18d99f82e1f2551675853
"
run <<'CMD'
flux install --namespace=p07-06-flux --components=source-controller,kustomize-controller,helm-controller,notification-controller --components-extra=image-reflector-controller,image-automation-controller --export > flux.yaml; grep -c '^kind: Deployment' flux.yaml; grep 'image: ghcr.io' flux.yaml | sort
CMD
echo "$DIGESTS" | while read -r c d; do [ -n "$c" ] && sed -i.bak -E "s#(image: ghcr.io/fluxcd/$c:v[0-9.]+)#\\1@$d#" flux.yaml; done
# The lockdown, as flags on the controllers (the multi-tenancy guide's list), and
# the namespace label at enforce: kubectl applies a Namespace before the
# Deployments, so admission enforces restricted when the controller Pods are made.
cat >kustomization.yaml <<'YAML'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: [flux.yaml]
patches:
  - target: {kind: Deployment, name: "(kustomize-controller|helm-controller|notification-controller|image-reflector-controller|image-automation-controller)"}
    patch: |
      - {op: add, path: /spec/template/spec/containers/0/args/-, value: --no-cross-namespace-refs=true}
  - target: {kind: Deployment, name: "(kustomize-controller|helm-controller)"}
    patch: |
      - {op: add, path: /spec/template/spec/containers/0/args/-, value: --default-service-account=default}
  - target: {kind: Namespace, name: p07-06-flux}
    patch: |
      apiVersion: v1
      kind: Namespace
      metadata:
        name: p07-06-flux
        labels:
          pod-security.kubernetes.io/enforce: restricted
          pod-security.kubernetes.io/audit: restricted
          pod-security.kubernetes.io/warn: restricted
YAML
run <<'CMD'
kubectl apply -k . | grep -c created; kubectl -n p07-06-flux rollout status deploy --timeout=300s 2>&1 | tail -6
CMD
run <<'CMD'
kubectl -n p07-06-flux get deploy kustomize-controller -o jsonpath='{range .spec.template.spec.containers[0].args[*]}{@}{"\n"}{end}'
CMD
run <<'CMD'
kubectl -n p07-06-flux get deploy kustomize-controller -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'; kubectl -n p07-06-flux get pods --no-headers | awk '{print $1, $2, $3}' | sed -E 's/-[0-9a-f]{8,10}-[a-z0-9]{5}//'; echo "namespace enforce level: $(kubectl get ns p07-06-flux -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
CMD

echo '## step 4: manifests as OCI artifacts: push, sign, verify, reconcile'
pf p07-06-registry svc/registry $PF_REG 5000
pf p07-06-git svc/gitea $PF_GIT 3000
wait_until 60 curl -fs http://localhost:$PF_REG/v2/
mkdir -p v1/base v1/app
cat >v1/base/netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny}
spec: {podSelector: {}, policyTypes: [Ingress, Egress]}
YAML
cat >v1/base/site.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: site}
data: {index.html: "bookstore config 1.0.0"}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: legacy}
data: {note: "removed in 1.1.0"}
YAML
cat >v1/app/web.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
$POD
      containers:
        - name: web
          image: $BUSYBOX # 1.36.1
          command: ["httpd", "-f", "-p", "8080", "-h", "/www"]
          $CSC
          ports: [{containerPort: 8080}]
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
          readinessProbe: {httpGet: {path: /, port: 8080}}
          volumeMounts: [{name: site, mountPath: /www}]
      volumes: [{name: site, configMap: {name: site}}]
YAML
cp -r v1 v2; rm v2/base/site.yaml
cat >v2/base/site.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: site}
data: {index.html: "bookstore config 1.1.0"}
YAML
cp -r v2 v3; perl -pi -e 's/1\.1\.0/1.2.0/' v3/base/site.yaml
push() { # push TAG DIR: push the directory as an artifact, print the digest
  flux push artifact oci://localhost:$PF_REG/app-config:$1 --path=$2 --insecure-registry \
    --source="lab-script" --revision="$1@sha1:$(tarsha $2)" -o json | jq -r .digest
}
run <<'CMD'
D1=$(push 1.0.0 v1); echo "pushed 1.0.0 as $D1"; flux list artifacts oci://localhost:$PF_REG/app-config --insecure-registry 2>&1 | head -5
CMD
D1=$(push 1.0.0 v1 2>/dev/null)
export COSIGN_PASSWORD=lab-throwaway
run <<'CMD'
cosign generate-key-pair >/dev/null 2>&1; ls cosign.key cosign.pub; cosign sign --key cosign.key --use-signing-config=false --tlog-upload=false --yes localhost:$PF_REG/app-config@$D1 2>&1 | grep -v deprecated | tail -3
CMD
kubectl -n $FNS create secret generic cosign-pub --from-file=cosign.pub=cosign.pub >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata: {name: app-config, namespace: $FNS}
spec:
  interval: 1m
  url: oci://$RIN/app-config
  insecure: true
  ref: {semver: ">=1.0.0"}
  verify: {provider: cosign, secretRef: {name: cosign-pub}}
YAML
echo '## step 5: dependsOn: the app Kustomization is applied before the one it needs (deliberate order)'
kubectl apply -f - >/dev/null <<YAML
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: app, namespace: $FNS}
spec:
  interval: 1m
  timeout: 2m
  retryInterval: 15s
  serviceAccountName: kustomize-controller
  sourceRef: {kind: OCIRepository, name: app-config}
  path: ./app
  targetNamespace: p07-06-app
  prune: true
  dependsOn: [{name: app-base}]
  healthChecks: [{apiVersion: apps/v1, kind: Deployment, name: web, namespace: p07-06-app}]
YAML
sleep 15
run <<'CMD'
kubectl -n p07-06-flux get kustomization app -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}{"\n"}'
CMD
kubectl apply -f - >/dev/null <<YAML
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: app-base, namespace: $FNS}
spec:
  interval: 1m
  serviceAccountName: kustomize-controller
  sourceRef: {kind: OCIRepository, name: app-config}
  path: ./base
  targetNamespace: p07-06-app
  prune: true
  wait: true
YAML
wait_until 240 "kubectl -n $FNS get kustomization app -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -q True"
run <<'CMD'
flux get sources oci -n p07-06-flux; flux get kustomizations -n p07-06-flux
CMD
run <<'CMD'
kubectl -n p07-06-flux get ocirepository app-config -o jsonpath='{.status.conditions[?(@.type=="SourceVerified")].message}{"\n"}'
CMD

echo '## step 6: drift correction: a manual edit is reverted on the next interval'
run <<'CMD'
kubectl -n p07-06-app scale deploy/web --replicas=4; kubectl -n p07-06-app get deploy web -o jsonpath='replicas after the edit: {.spec.replicas}{"\n"}'
CMD
wait_until 150 "[ \"\$(kubectl -n p07-06-app get deploy web -o jsonpath='{.spec.replicas}')\" = 2 ]"
run <<'CMD'
kubectl -n p07-06-app get deploy web -o jsonpath='replicas after drift correction: {.spec.replicas}{"\n"}'; kubectl -n p07-06-app get deploy web -o jsonpath='{.metadata.managedFields[*].manager}{"\n"}'
CMD

echo '## step 7: version 1.1.0 (signed) removes one object, and prune deletes it'
run <<'CMD'
kubectl -n p07-06-app get cm
CMD
D2=$(push 1.1.0 v2 2>/dev/null)
cosign sign --key cosign.key --use-signing-config=false --tlog-upload=false --yes localhost:$PF_REG/app-config@$D2 >/dev/null 2>&1
run <<'CMD'
flux reconcile source oci app-config -n p07-06-flux | tail -2; flux reconcile kustomization app-base -n p07-06-flux | tail -1; kubectl -n p07-06-app get cm
CMD

echo '## step 8: deliberate: version 1.2.0 is pushed unsigned, and verification refuses it'
D3=$(push 1.2.0 v3 2>/dev/null)
run <<'CMD'
flux reconcile source oci app-config -n p07-06-flux 2>&1 | tail -3; kubectl -n p07-06-flux get ocirepository app-config -o jsonpath='ready={.status.conditions[?(@.type=="Ready")].status} serving={.status.artifact.revision}{"\n"}{.status.conditions[?(@.type=="SourceVerified")].message}{"\n"}'
CMD
run <<'CMD'
kubectl -n p07-06-app get cm site -o jsonpath='{.data.index\.html}{"\n"}'
CMD

echo '## step 9: a chart in the registry, installed by a HelmRelease with drift detection'
mkdir -p chart/demo/templates pkg
cat >chart/demo/Chart.yaml <<'YAML'
apiVersion: v2
name: demo
version: 0.1.0
appVersion: "1.0"
YAML
cat >chart/demo/values.yaml <<YAML
image: $BUSYBOX # 1.36.1
readyFile: /tmp/ready
YAML
cat >chart/demo/templates/deployment.yaml <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: {{ .Release.Name }}}
spec:
  replicas: 1
  selector: {matchLabels: {app: {{ .Release.Name }}}}
  template:
    metadata: {labels: {app: {{ .Release.Name }}}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: demo
          image: {{ .Values.image }}
          command: ["sh", "-c", "touch /tmp/ready; sleep 3600"]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
          readinessProbe: {exec: {command: ["cat", "{{ .Values.readyFile }}"]}, periodSeconds: 5}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
helm package chart/demo -d pkg >/dev/null
run <<'CMD'
helm push pkg/demo-0.1.0.tgz oci://localhost:$PF_REG/charts --plain-http 2>&1 | grep -E 'Pushed|Digest'
CMD
kubectl apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata: {name: charts, namespace: $FNS}
spec: {type: oci, interval: 1m, url: "oci://$RIN/charts", insecure: true}
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata: {name: demo, namespace: $FNS}
spec:
  interval: 1m
  timeout: 45s
  serviceAccountName: helm-controller
  releaseName: demo
  targetNamespace: p07-06-helm
  storageNamespace: p07-06-helm
  chart: {spec: {chart: demo, version: "0.x", interval: 1m, sourceRef: {kind: HelmRepository, name: charts}}}
  driftDetection: {mode: enabled}
  install: {remediation: {retries: 2}}
  upgrade: {remediation: {retries: 1, strategy: rollback}}
  rollback: {cleanupOnFail: true}
YAML
wait_until 240 "kubectl -n $FNS get helmrelease demo -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -q True"
run <<'CMD'
flux get helmreleases -n p07-06-flux; kubectl -n p07-06-helm get deploy demo
CMD
run <<'CMD'
kubectl -n p07-06-helm scale deploy/demo --replicas=3; kubectl -n p07-06-helm get deploy demo -o jsonpath='replicas after the edit: {.spec.replicas}{"\n"}'
CMD
wait_until 150 "[ \"\$(kubectl -n p07-06-helm get deploy demo -o jsonpath='{.spec.replicas}')\" = 1 ]"
run <<'CMD'
kubectl -n p07-06-helm get deploy demo -o jsonpath='replicas after drift detection: {.spec.replicas}{"\n"}'; kubectl -n p07-06-flux get events --field-selector involvedObject.kind=HelmRelease --no-headers 2>&1 | tail -3 | cut -c1-200
CMD

echo '## step 10: deliberate: chart 0.2.0 never becomes ready, the upgrade fails and rolls back'
perl -pi -e 's/^version: 0.1.0/version: 0.2.0/' chart/demo/Chart.yaml
perl -pi -e 's#^readyFile: .*#readyFile: /tmp/missing#' chart/demo/values.yaml
helm package chart/demo -d pkg >/dev/null; helm push pkg/demo-0.2.0.tgz oci://localhost:$PF_REG/charts --plain-http >/dev/null 2>&1
wait_until 360 "kubectl -n $FNS get helmrelease demo -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].reason}' | grep -q -i 'fail'"
sleep 90
run <<'CMD'
kubectl -n p07-06-flux get helmrelease demo -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' | cut -c1-230
CMD
run <<'CMD'
kubectl -n p07-06-helm get secrets -l owner=helm,name=demo -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.labels.status}{"\n"}{end}'; kubectl -n p07-06-helm get deploy demo
CMD
echo '## step 11: chart 0.2.1 fixes the probe, and the release moves forward'
perl -pi -e 's/^version: 0.2.0/version: 0.2.1/' chart/demo/Chart.yaml
perl -pi -e 's#^readyFile: .*#readyFile: /tmp/ready#' chart/demo/values.yaml
helm package chart/demo -d pkg >/dev/null; helm push pkg/demo-0.2.1.tgz oci://localhost:$PF_REG/charts --plain-http >/dev/null 2>&1
wait_until 300 "kubectl -n $FNS get helmrelease demo -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].message}' | grep -q 'demo@0.2.1'"
run <<'CMD'
flux get helmreleases -n p07-06-flux; kubectl -n p07-06-helm get deploy demo
CMD

echo '## step 12: Gitea as a Git source, and a SOPS (age) secret decrypted by kustomize-controller'
GP=$(openssl rand -hex 12)
kubectl -n p07-06-git exec deploy/gitea -- gitea admin user create --admin --username lab-admin --password "$GP" --email lab@localhost --must-change-password=false >/dev/null 2>&1
wait_until 60 curl -fs http://localhost:$PF_GIT/api/healthz
curl -fsS -u "lab-admin:$GP" -H 'Content-Type: application/json' -d '{"name":"fleet","default_branch":"main"}' http://localhost:$PF_GIT/api/v1/user/repos >/dev/null
age-keygen -o age.agekey >/dev/null 2>&1
AGE_PUB=$(age-keygen -y age.agekey)
mkdir -p fleet/auto fleet/secrets && cd fleet && git init -q -b main
git config user.name lab; git config user.email lab@localhost
cat >auto/deployment.yaml <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: ticker}
spec:
  replicas: 1
  selector: {matchLabels: {app: ticker}}
  template:
    metadata: {labels: {app: ticker}}
    spec:
$POD
      containers:
        - name: ticker
          image: $BUSYBOX_OLD # {"\$imagepolicy": "p07-06-flux:busybox"}
          command: ["sleep", "3600"]
          $CSC
          resources: {requests: {cpu: 10m, memory: 8Mi}, limits: {memory: 32Mi}}
YAML
cat >secrets/db.yaml <<YAML
apiVersion: v1
kind: Secret
metadata: {name: db-credentials, namespace: p07-06-auto}
stringData: {password: "$(openssl rand -hex 8)"}
YAML
cp secrets/db.yaml ../db.plain.yaml
run <<'CMD'
sops --encrypt --age "$AGE_PUB" --encrypted-regex '^(data|stringData)$' --in-place secrets/db.yaml; grep -vE '^ {12}[A-Za-z0-9+/=]{20,}$' secrets/db.yaml | cut -c1-84
CMD
git add -A && git commit -q -m "fleet: auto deployment and an encrypted secret" && git remote add origin "http://lab-admin:$GP@localhost:$PF_GIT/lab-admin/fleet.git" && git push -q origin main 2>&1 | tail -1
cd "$work"
kubectl -n $FNS create secret generic gitea-auth --from-literal=username=lab-admin --from-literal=password="$GP" >/dev/null
kubectl -n $FNS create secret generic sops-age --from-file=age.agekey=age.agekey >/dev/null
kubectl apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: {name: fleet, namespace: $FNS}
spec:
  interval: 10m
  url: http://$GIN/lab-admin/fleet.git
  ref: {branch: main}
  secretRef: {name: gitea-auth}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: secrets, namespace: $FNS}
spec:
  interval: 5m
  serviceAccountName: kustomize-controller
  sourceRef: {kind: GitRepository, name: fleet}
  path: ./secrets
  prune: true
  decryption: {provider: sops, secretRef: {name: sops-age}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: auto, namespace: $FNS}
spec:
  interval: 5m
  serviceAccountName: kustomize-controller
  sourceRef: {kind: GitRepository, name: fleet}
  path: ./auto
  targetNamespace: p07-06-auto
  prune: true
  wait: true
  timeout: 2m
YAML
kubectl -n $FNS wait --for=condition=Ready kustomization/secrets kustomization/auto --timeout=240s >/dev/null 2>&1
run <<'CMD'
flux get sources git -n p07-06-flux; flux get kustomizations secrets auto -n p07-06-flux
CMD
run <<'CMD'
echo "stored in Git, ciphertext:  $(grep -c 'ENC\[' fleet/secrets/db.yaml) encrypted line(s); plaintext found: $(grep -c "$(awk -F'"' '/password/ {print $2}' db.plain.yaml)" fleet/secrets/db.yaml)"; echo "in the cluster, same value: $([ "$(kubectl -n p07-06-auto get secret db-credentials -o jsonpath='{.data.password}' | base64 -d)" = "$(awk -F'"' '/password/ {print $2}' db.plain.yaml)" ] && echo yes || echo no)"
CMD

echo '## step 13: image automation commits a newer tag and digest to Git'
kubectl apply -f - >/dev/null <<YAML
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImageRepository
metadata: {name: busybox, namespace: $FNS}
spec: {image: docker.io/library/busybox, interval: 1m}
---
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImagePolicy
metadata: {name: busybox, namespace: $FNS}
spec:
  imageRepositoryRef: {name: busybox}
  filterTags: {pattern: '^1\.36\.[0-9]+\$'}
  policy: {semver: {range: ">=1.36.0 <1.37.0"}}
  digestReflectionPolicy: IfNotPresent
---
apiVersion: image.toolkit.fluxcd.io/v1
kind: ImageUpdateAutomation
metadata: {name: fleet, namespace: $FNS}
spec:
  interval: 1m
  sourceRef: {kind: GitRepository, name: fleet}
  git:
    checkout: {ref: {branch: main}}
    commit:
      author: {name: fluxbot, email: fluxbot@localhost}
      messageTemplate: "fleet: image update\n\n{{ .Changed.Summary }}"
    push: {branch: main}
  update: {path: ./auto, strategy: Setters}
YAML
wait_until 300 "kubectl -n $FNS get imageupdateautomation fleet -o jsonpath='{.status.lastPushCommit}' | grep -q ."
run <<'CMD'
kubectl -n p07-06-flux get imagepolicy busybox -o jsonpath='{.status.latestRef.tag} {.status.latestRef.digest}{"\n"}'; kubectl -n p07-06-flux get imagerepository busybox -o jsonpath='{.status.lastScanResult.tagCount} tags scanned{"\n"}'
CMD
run <<'CMD'
git -C fleet pull -q --rebase origin main 2>&1 | tail -1; git -C fleet log -1 --format='author: %an%n%B'; git -C fleet diff HEAD~1 -- auto/deployment.yaml | grep '^[-+] .*image:'
CMD
flux reconcile source git fleet -n $FNS >/dev/null 2>&1
wait_until 150 "kubectl -n p07-06-auto get deploy ticker -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -q '1.36.1'"
run <<'CMD'
kubectl -n p07-06-auto get deploy ticker -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
CMD

echo '## step 14: notifications: a Provider and an Alert to a sink, and a Receiver that triggers a pull'
kubectl apply -f - >/dev/null <<YAML
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Provider
metadata: {name: sink, namespace: $FNS}
spec: {type: generic, address: "http://sink.p07-06-notify.svc.cluster.local:8080/cgi-bin/sink"}
---
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Alert
metadata: {name: lab, namespace: $FNS}
spec:
  providerRef: {name: sink}
  eventSeverity: info
  eventSources: [{kind: Kustomization, name: "*"}, {kind: GitRepository, name: "*"}]
---
apiVersion: v1
kind: Secret
metadata: {name: receiver-token, namespace: $FNS}
stringData: {token: "$(openssl rand -hex 16)"}
---
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Receiver
metadata: {name: gitea, namespace: $FNS}
spec:
  type: generic
  secretRef: {name: receiver-token}
  resources: [{kind: GitRepository, name: fleet}]
YAML
sleep 10
cd fleet && cat >auto/note.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: note, namespace: p07-06-auto}
data: {pushed-by: "a person, then the Receiver"}
YAML
git add -A && git commit -q -m "fleet: add a note" && git push -q origin main 2>&1 | tail -1; cd "$work"
pf p07-06-flux svc/webhook-receiver $PF_HOOK 80
sleep 3
run <<'CMD'
flux get sources git -n p07-06-flux | tail -1 | awk '{print "before the webhook: revision", $2}'; curl -s -o /dev/null -w 'webhook answered HTTP %{http_code}\n' -X POST http://localhost:$PF_HOOK$(kubectl -n p07-06-flux get receiver gitea -o jsonpath='{.status.webhookPath}'); sleep 8; flux get sources git -n p07-06-flux | tail -1 | awk '{print "after the webhook:  revision", $2}'
CMD
wait_until 120 "kubectl -n p07-06-auto get cm note"
run <<'CMD'
kubectl -n p07-06-auto get cm note; kubectl -n p07-06-notify exec deploy/sink -- cat /tmp/events.log | jq -r 'select(.involvedObject.kind=="Kustomization") | [.involvedObject.name, .reason, (.message | .[0:70])] | @tsv' | sort | uniq | head -6
CMD

echo '## step 15: a tenant under its own ServiceAccount, and what the lockdown refuses'
run <<'CMD'
flux create tenant tenant-a --with-namespace=p07-06-tenant-a --skip-namespace --export
CMD
flux create tenant tenant-a --with-namespace=p07-06-tenant-a --skip-namespace --export | kubectl apply -f - >/dev/null
mkdir -p t/ok t/escape
cat >t/ok/cm.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: tenant-a-config, namespace: p07-06-tenant-a}
data: {owner: tenant-a}
YAML
cat >t/escape/cm.yaml <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: not-yours, namespace: p07-06-tenant-b}
data: {owner: tenant-a}
YAML
flux push artifact oci://localhost:$PF_REG/tenant-a:1.0.0 --path=t --insecure-registry --source=lab-script --revision="1.0.0@sha1:$(tarsha t)" >/dev/null 2>&1
kubectl apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata: {name: tenant-a, namespace: p07-06-tenant-a}
spec: {interval: 5m, url: "oci://$RIN/tenant-a", insecure: true, ref: {tag: 1.0.0}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: ok, namespace: p07-06-tenant-a}
spec: {interval: 5m, retryInterval: 30s, serviceAccountName: tenant-a, sourceRef: {kind: OCIRepository, name: tenant-a}, path: ./ok, prune: true}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: escape, namespace: p07-06-tenant-a}
spec: {interval: 5m, retryInterval: 30s, serviceAccountName: tenant-a, sourceRef: {kind: OCIRepository, name: tenant-a}, path: ./escape, prune: true}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: platform-source, namespace: p07-06-tenant-a}
spec: {interval: 5m, retryInterval: 30s, serviceAccountName: tenant-a, sourceRef: {kind: OCIRepository, name: app-config, namespace: p07-06-flux}, path: ./base, prune: true}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: no-account, namespace: p07-06-tenant-a}
spec: {interval: 5m, retryInterval: 30s, sourceRef: {kind: OCIRepository, name: tenant-a}, path: ./ok, prune: true}
YAML
wait_until 120 "kubectl -n p07-06-tenant-a get cm tenant-a-config"
run <<'CMD'
kubectl -n p07-06-tenant-a get cm tenant-a-config
CMD
echo '## step 16: deliberate: the tenant reaches into another namespace, a platform source, and runs with no account'
run <<'CMD'
for k in escape platform-source no-account; do echo "-- $k"; kubectl -n p07-06-tenant-a get kustomization $k -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' | cut -c1-260; echo; done; kubectl -n p07-06-tenant-b get cm not-yours 2>&1
CMD

echo '## step 17: the footprint'
sleep 5
PEAK=$(sort -n "$work/mem.txt" | tail -1)
run <<'CMD'
docker stats --no-stream --format 'node container: {{.MemUsage}} ({{.MemPerc}} of the engine memory)' "$NODE"; kubectl get pods -A --no-headers | grep -c ' Running '
CMD
echo "node memory before Flux and the lab: ${BASE_MIB} MiB; peak sampled during the lab: ${PEAK} MiB; difference: $((PEAK-BASE_MIB)) MiB"
echo '$ cat /proc/pressure/memory'
cat /proc/pressure/memory 2>/dev/null || echo '(not available on this host)'
echo
echo "## step 18: cleanup: workloads pruned, Flux uninstalled, namespaces deleted"
run <<'CMD'
teardown 2>&1 | tail -n 25
CMD
run <<'CMD'
kubectl get ns | grep -c p07-06; kubectl get crd | grep -c fluxcd; kubectl get clusterrole,clusterrolebinding | grep -c -E "flux|gotk"
CMD
