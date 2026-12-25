#!/usr/bin/env bash
# Lab 07.02, depth steps: Kustomize generators, replacements, components,
# transformer configurations, failing builds, schema validation, and a KRM
# exec function. Its output is appended to the chapter's transcript as steps
# 9a to 9i.
#
# What it shows: only `kubectl kustomize` output, and the output of two
# pinned tools, kustomize v5.8.1 (the standalone build, which has the exec
# flag that kubectl lacks) and kubeconform v0.8.0.
# What it creates: scratch directories under mktemp -d, deleted on exit, and
# two downloaded binaries in the same directory. It starts no cluster and
# creates no namespace, so there is nothing to label; it sets KUBECONFIG to
# /dev/null so no command can reach a cluster, and no step touches a cloud.
# The scratch Deployments are only rendered, never applied, and carry the
# baseline of docs/security-first-authoring.md section 1 anyway.
#
# Run it from anywhere: it changes into the guide's full-guide/ directory.
# Needs curl, tar, sha256sum, python3, kubectl and a Linux amd64 machine.
set +e

cd "$(dirname "$0")/../../.." || exit 2
[ -d examples/bookstore/kustomize ] || { echo "run this from the guide's full-guide/ directory" >&2; exit 2; }
export KUBECONFIG=/dev/null
work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT
touch "$work/.p07-02-scratch"
export work
export PATH="$work/bin:$PATH"

# Read a command from stdin, print it exactly as it runs, then run it in a
# subshell. The scratch directory's name varies, so output shows it as <work>.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; ( eval "$cmd" ) 2>&1 | sed "s#$work#<work>#g"; echo; }

echo '## step 9a: pinned tools, and the Kustomize that kubectl embeds'
run <<'CMD'
kubectl version --client | sed -n '1,2p'
kubectl kustomize --help | grep -cE -e '--enable-exec' ; kubectl kustomize --help | grep -oE -e '--(enable-alpha-plugins|enable-helm|load-restrictor)' | sort -u
CMD
run <<'CMD'
mkdir -p "$work/bin" "$work/dl" && cd "$work/dl" &&
KSHA=029a7f0f4e1932c52a0476cf02a0fd855c0bb85694b82c338fc648dcb53a819d &&
curl -fsSLO https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.1/kustomize_v5.8.1_linux_amd64.tar.gz &&
curl -fsSLO https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.8.1/checksums.txt &&
echo "$KSHA  kustomize_v5.8.1_linux_amd64.tar.gz" | sha256sum -c - &&
grep -c "$KSHA" checksums.txt &&
tar -xzf kustomize_v5.8.1_linux_amd64.tar.gz -C "$work/bin" kustomize && kustomize version
CMD
run <<'CMD'
cd "$work/dl" &&
CSHA=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883 &&
curl -fsSLO https://github.com/yannh/kubeconform/releases/download/v0.8.0/kubeconform-linux-amd64.tar.gz &&
curl -fsSLO https://github.com/yannh/kubeconform/releases/download/v0.8.0/CHECKSUMS &&
echo "$CSHA  kubeconform-linux-amd64.tar.gz" | sha256sum -c - &&
grep -c "$CSHA" CHECKSUMS &&
tar -xzf kubeconform-linux-amd64.tar.gz -C "$work/bin" kubeconform && kubeconform -v
CMD
# Silent gate: the && chains above stop extraction when a checksum does not
# match, but the script runs under set +e. Stop here rather than go on with
# missing binaries. It prints nothing when both tools are in place.
[ -x "$work/bin/kustomize" ] && [ -x "$work/bin/kubeconform" ] \
  || { echo "kustomize or kubeconform missing after the checksum checks; stopping" >&2; exit 1; }

echo '## step 9b: configMapGenerator, merge and replace, and the hash suffix'
run <<'CMD'
mkdir -p "$work/app/base" "$work/app/overlays/dev" "$work/app/overlays/prod"
cat > "$work/app/base/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: catalog-demo
spec:
  replicas: 1
  selector:
    matchLabels: {app: catalog-demo}
  template:
    metadata:
      labels: {app: catalog-demo}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: catalog
          image: bookstore/catalog:dev
          envFrom:
            - configMapRef: {name: catalog-config}
          env:
            - name: PUBLIC_URL
              value: https://placeholder/api
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: config, mountPath: /etc/catalog}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: config
          configMap: {name: catalog-config}
EOF
cat > "$work/app/base/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - deployment.yaml
configMapGenerator:
  - name: catalog-config
    literals:
      - LOG_LEVEL=info
      - CACHE_TTL_SECONDS=60
EOF
cat > "$work/app/overlays/dev/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
configMapGenerator:
  - name: catalog-config
    behavior: merge
    literals:
      - LOG_LEVEL=debug
      - FEATURE_X=on
EOF
cat > "$work/app/overlays/prod/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
configMapGenerator:
  - name: catalog-config
    behavior: replace
    literals:
      - LOG_LEVEL=warn
EOF
for o in base overlays/dev overlays/prod; do echo "== $o"; kubectl kustomize "$work/app/$o" | awk 'BEGIN{RS="\n---\n"} /kind: ConfigMap/' | sed -n '/^data:/,$p'; kubectl kustomize "$work/app/$o" | grep -E 'name: catalog-config' | sort | uniq -c; done
CMD
run <<'CMD'
names() { kubectl kustomize "$1" | grep -oE 'catalog-config-[a-z0-9]+' | sort -u; }
echo "before: $(names "$work/app/base")"
sed -i 's/CACHE_TTL_SECONDS=60/CACHE_TTL_SECONDS=61/' "$work/app/base/kustomization.yaml"
echo "after one literal changed: $(names "$work/app/base")"
sed -i 's/CACHE_TTL_SECONDS=61/CACHE_TTL_SECONDS=60/' "$work/app/base/kustomization.yaml"
CMD
run <<'CMD'
mkdir -p "$work/app/opts" && cat > "$work/app/opts/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
generatorOptions:
  disableNameSuffixHash: true
  immutable: true
  labels: {app.kubernetes.io/part-of: bookstore}
  annotations: {example.com/owner: platform}
configMapGenerator:
  - name: fixed-name
    literals: [KEY=value]
EOF
kubectl kustomize "$work/app/opts"
CMD

echo '## step 9c: replacements: one value, written where it is needed'
run <<'CMD'
cat > "$work/app/base/ingress.yaml" <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: catalog
spec:
  rules:
    - host: catalog.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service: {name: catalog-demo, port: {number: 8080}}
EOF
(cd "$work/app/base" && kustomize edit add resource ingress.yaml)
mkdir -p "$work/app/overlays/edge" && cat > "$work/app/overlays/edge/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../base
patches:
  - target: {kind: Ingress, name: catalog}
    patch: |-
      - op: replace
        path: /spec/rules/0/host
        value: books.example.com
replacements:
  - source:
      kind: Ingress
      name: catalog
      fieldPath: spec.rules.0.host
    targets:
      - select: {kind: Deployment, name: catalog-demo}
        fieldPaths:
          - spec.template.spec.containers.[name=catalog].env.[name=PUBLIC_URL].value
        options: {delimiter: "/", index: 2}
      - select: {kind: Ingress, name: catalog}
        fieldPaths:
          - metadata.annotations.[example.com/public-host]
        options: {create: true}
EOF
kubectl kustomize "$work/app/overlays/edge" | grep -nE 'host:|PUBLIC_URL|value: https|public-host'
CMD
run <<'CMD'
# deliberate: a target path that names an env var the Deployment does not have
mkdir -p "$work/app/overlays/edge-bad" &&
sed 's/\[name=PUBLIC_URL\]/[name=NO_SUCH_VAR]/' "$work/app/overlays/edge/kustomization.yaml" > "$work/app/overlays/edge-bad/kustomization.yaml" &&
kubectl kustomize "$work/app/overlays/edge-bad"
CMD

echo '## step 9d: a component with its own patch, generator and resource'
run <<'CMD'
mkdir -p "$work/app/components/pdb" "$work/app/overlays/ha"
cat > "$work/app/components/pdb/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1alpha1
kind: Component
resources:
  - pdb.yaml
patches:
  - target: {kind: Deployment, name: catalog-demo}
    patch: |-
      - op: add
        path: /metadata/annotations
        value: {example.com/disruption-budget: "1"}
configMapGenerator:
  - name: catalog-config
    behavior: merge
    literals: [DRAIN_GRACE_SECONDS=30]
EOF
cat > "$work/app/components/pdb/pdb.yaml" <<'EOF'
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: catalog-demo
spec:
  maxUnavailable: 1
  selector:
    matchLabels: {app: catalog-demo}
EOF
cat > "$work/app/overlays/ha/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namePrefix: ha-
resources:
  - ../../base
components:
  - ../../components/pdb
EOF
kubectl kustomize "$work/app/overlays/ha" | grep -E '^kind:|^  name:|disruption-budget|DRAIN_GRACE|maxUnavailable|name: ha-catalog-config' | sort | uniq -c
CMD
echo '## step 9e: a transformer configuration, so that namePrefix reaches a custom resource'
run <<'CMD'
cp -r examples/bookstore/kustomize "$work/kz" && mkdir -p "$work/kz/overlays/pfx" &&
cat > "$work/kz/overlays/pfx/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namePrefix: v2-
resources:
  - ../dev
components:
  - ../../components/keda
EOF
kubectl kustomize "$work/kz/overlays/pfx" | awk 'BEGIN{RS="\n---\n"} /kind: ScaledObject/' | grep -E '^  name:|^  scaleTargetRef:|^    name:'
CMD
run <<'CMD'
cat > "$work/kz/overlays/pfx/scaledobject-names.yaml" <<'EOF'
nameReference:
  - kind: Deployment
    version: v1
    group: apps
    fieldSpecs:
      - kind: ScaledObject
        group: keda.sh
        version: v1alpha1
        path: spec/scaleTargetRef/name
EOF
printf 'configurations:\n  - scaledobject-names.yaml\n' >> "$work/kz/overlays/pfx/kustomization.yaml"
kubectl kustomize "$work/kz/overlays/pfx" | awk 'BEGIN{RS="\n---\n"} /kind: ScaledObject/' | grep -E '^  name:|^  scaleTargetRef:|^    name:'
CMD

echo '## step 9f: reading failing builds, and a patch that fails silently (deliberate)'
run <<'CMD'
# 1: a path that does not exist
mkdir -p "$work/bad1" && printf 'resources:\n  - missing.yaml\n' > "$work/bad1/kustomization.yaml"
kubectl kustomize "$work/bad1"
CMD
run <<'CMD'
# 2: a file outside the kustomization root, then the same build with the flag
mkdir -p "$work/bad2" && cp "$work/app/base/ingress.yaml" "$work/shared.yaml"
printf 'resources:\n  - ../shared.yaml\n' > "$work/bad2/kustomization.yaml"
kubectl kustomize "$work/bad2"
kubectl kustomize --load-restrictor LoadRestrictionsNone "$work/bad2" | grep -E '^kind:|^  name:'
CMD
run <<'CMD'
# 3a: a patch with a target that matches nothing is not an error
mkdir -p "$work/bad3" && cat > "$work/bad3/kustomization.yaml" <<'EOF'
resources:
  - ../app/base
patches:
  - target: {kind: Deployment, name: catalogue-demo}
    patch: |-
      - op: replace
        path: /spec/replicas
        value: 3
EOF
kubectl kustomize "$work/bad3" | grep -n 'replicas'; echo "exit ${PIPESTATUS[0]}"
CMD
run <<'CMD'
# 3b: a patch with no target, whose own metadata names nothing in the build
mkdir -p "$work/bad3b" && cat > "$work/bad3b/kustomization.yaml" <<'EOF'
resources:
  - ../app/base
patches:
  - patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: catalogue-demo
      spec:
        replicas: 3
EOF
kubectl kustomize "$work/bad3b"
CMD
run <<'CMD'
# 4: the same object twice
mkdir -p "$work/bad4" && cp "$work/app/base/deployment.yaml" "$work/bad4/a.yaml" && cp "$work/app/base/deployment.yaml" "$work/bad4/b.yaml"
printf 'resources:\n  - a.yaml\n  - b.yaml\n' > "$work/bad4/kustomization.yaml"
kubectl kustomize "$work/bad4"
CMD

echo '## step 9g: schema validation of the render, with no cluster'
run <<'CMD'
kubectl kustomize examples/bookstore/kustomize/overlays/prod | kubeconform -strict -kubernetes-version 1.37.0 -summary -
CMD
run <<'CMD'
kubectl kustomize "$work/kz/overlays/pfx" | kubeconform -strict -kubernetes-version 1.37.0 -summary -
kubectl kustomize "$work/kz/overlays/pfx" | kubeconform -strict -kubernetes-version 1.37.0 -ignore-missing-schemas -summary -
CMD
run <<'CMD'
# deliberate: kustomize merges a misspelt field without complaint
mkdir -p "$work/typo" && cat > "$work/typo/kustomization.yaml" <<'EOF'
resources:
  - ../app/base
patches:
  - target: {kind: Deployment, name: catalog-demo}
    patch: |-
      - op: add
        path: /spec/replicass
        value: 3
EOF
kubectl kustomize "$work/typo" | grep -n 'replicass'
kubectl kustomize "$work/typo" | kubeconform -strict -kubernetes-version 1.37.0 -summary -
CMD

echo '## step 9h: a KRM exec function is alpha, off by default, and not in kubectl'
run <<'CMD'
mkdir -p "$work/fn" && cd "$work/fn" &&
cat > greeter.sh <<'EOF'
#!/bin/sh
# An exec KRM function: read a ResourceList on stdin, print one on stdout.
in=$(cat)
greeting=$(printf '%s\n' "$in" | sed -n 's/^ *greeting: *//p' | head -1)
cat <<OUT
apiVersion: config.kubernetes.io/v1
kind: ResourceList
items:
  - apiVersion: v1
    kind: ConfigMap
    metadata:
      name: from-function
    data:
      greeting: "$greeting"
OUT
EOF
chmod +x greeter.sh &&
cat > greeter.yaml <<'EOF'
apiVersion: example.com/v1
kind: Greeter
metadata:
  name: hello
  annotations:
    config.kubernetes.io/function: |
      exec:
        path: ./greeter.sh
spec:
  greeting: hello from a function
EOF
printf 'generators:\n  - greeter.yaml\n' > kustomization.yaml
echo "-- kubectl kustomize, no flag"; kubectl kustomize .; echo "exit $?"
echo "-- kubectl kustomize --enable-alpha-plugins"; kubectl kustomize --enable-alpha-plugins .; echo "exit $?"
echo "-- kustomize build, no flag"; kustomize build .; echo "exit $?"
echo "-- kustomize build --enable-alpha-plugins --enable-exec"; kustomize build --enable-alpha-plugins --enable-exec .; echo "exit $?"
CMD
run <<'CMD'
# deliberate: a function that prints what kustomize sent it, then fails
cd "$work/fn" && mkdir -p ../fn2 && cp greeter.yaml ../fn2/greeter.yaml &&
printf '#!/bin/sh\ncat >&2\nexit 1\n' > ../fn2/greeter.sh && chmod +x ../fn2/greeter.sh &&
printf 'generators:\n  - greeter.yaml\n' > ../fn2/kustomization.yaml &&
kustomize build --enable-alpha-plugins --enable-exec ../fn2
CMD

echo '## step 9i: footprint and cleanup'
run <<'CMD'
python3 -I -c 'import resource, subprocess; subprocess.run(["kubectl", "kustomize", "examples/bookstore/kustomize/overlays/prod"], stdout=subprocess.DEVNULL, check=True); print("peak resident memory of kubectl kustomize (prod overlay):", resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss, "KiB")'
grep -E 'MemTotal|MemAvailable' /proc/meminfo
cat /proc/pressure/memory
CMD
run <<'CMD'
[ -f "$work/.p07-02-scratch" ] && find "$work" -mindepth 1 -delete && echo "files left in the scratch directory: $(find "$work" -mindepth 1 | wc -l)"
CMD
echo '## done'
