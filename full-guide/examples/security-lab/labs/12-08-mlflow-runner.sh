#!/usr/bin/env bash
# Lab 12.08, MLflow step, on a host that does not have the images yet.
#
# It builds the tracker image and the image the caller Pod runs, loads both
# into the kind cluster, and runs labs/12-08-mlflow.sh (steps 12 and 13). Then
# it checks, on the same image, the other statements the chapter makes about
# this MLflow release (steps 14a to 14e): what the image holds and what Trivy
# reports for it, the Host check, --gunicorn-opts, the server job runner and
# its memory, and one database shared by both stores. After each of these steps
# it asserts the result the chapter states and exits 1 if it differs. A passing
# assertion prints nothing.
#
# Run it only against a kind cluster you own. It creates the namespaces that
# 12-08-mlflow.sh creates (prefix p12-cve) and p12-chk-mlflow (restricted,
# default-deny, its own ServiceAccount), deletes them all, and leaves the two
# images in the local engine and the cluster. Nothing reaches a cloud: the
# outbound traffic is to the image registries, the package index, the Trivy
# release and the Trivy database.
set +e

K="${KUBECTL:-kubectl}"
NS=p12-chk-mlflow
IMG=bookstore/mlflow-auth:dev
TRIVY_V=0.76.1
TRIVY_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0

run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# has TEXT PATTERN MESSAGE: stop unless a line of TEXT matches PATTERN.
has() { grep -qE -- "$2" <<<"$1" || fail "$3"; }

cd "$(dirname "$0")/../../.." || exit 1
[ -f examples/bookstore/ml/tracking/mlflow.yaml ] || fail "not in the guide's full-guide/ directory"
python3 -c 'import yaml' 2>/dev/null || fail "python3 needs PyYAML"
[ "$(uname -s)-$(uname -m)" = Linux-x86_64 ] || fail "the pinned Trivy archive is linux/amd64"
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) fail "the Docker engine is remote (DOCKER_HOST is set)" ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) fail "the Docker context points at a remote engine" ;; esac
docker info >/dev/null 2>&1 || fail "docker is not reachable"
ctx=$("$K" config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) fail "kubectl context '$ctx' is not a kind cluster" ;; esac

WORK=$(mktemp -d)
trap '"$K" delete namespace "$NS" --ignore-not-found --wait=false >/dev/null 2>&1; rm -rf "$WORK"' EXIT

docker build -q -t "$IMG" examples/bookstore/ml/tracking >&2 || fail "tracker image build"
docker build -q -t bookstore/recommender-serve:dev examples/bookstore/ml/serve >&2 || fail "serve image build"
kind load docker-image "$IMG" bookstore/recommender-serve:dev --name "${ctx#kind-}" >&2 || fail "kind load"
curl -fsSL -o "$WORK/trivy.tgz" "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V/trivy_${TRIVY_V}_Linux-64bit.tar.gz" &&
  echo "$TRIVY_SHA  $WORK/trivy.tgz" | sha256sum -c - >&2 &&
  tar -xzf "$WORK/trivy.tgz" -C "$WORK" trivy || fail "trivy download or checksum"
export PATH="$WORK:$PATH" TRIVY_CACHE_DIR="$WORK/trivy-cache" TRIVY_DISABLE_TELEMETRY=true
export K NS IMG WORK

LAB_PREFIX=p12-cve bash examples/security-lab/labs/12-08-mlflow.sh || fail "12-08-mlflow.sh"

echo
echo "## step 14a: what the image holds, and what Trivy reports for it"
run <<'CMD'
docker run --rm --read-only "$IMG" python -c 'import sys, importlib.metadata as m; print("python", sys.version.split()[0]); d = {x.metadata["Name"]: x.version for x in m.distributions()}; print(len(d), "packages"); print(*(f"{n} {d[n]}" for n in ("mlflow", "mlflow-skinny", "mlflow-tracing", "pyarrow", "pillow", "uvicorn")), sep="\n")'
CMD
run <<'CMD'
trivy image --quiet --scanners vuln --format json -o "$WORK/scan.json" "$IMG"
trivy --version | awk 'NR==1 {print "trivy", $2} /UpdatedAt/ && !n++ {print "database updated", $2}'
jq -r '.Results[] | .Class as $c | .Vulnerabilities[]? | "\($c) \(.Severity)"' "$WORK/scan.json" | grep -E 'CRITICAL|HIGH' | sort | uniq -c
jq -r '.Results[] | select(.Class=="lang-pkgs") | .Vulnerabilities[]? | select(.Severity=="HIGH" or .Severity=="CRITICAL") | "\(.VulnerabilityID) \(.PkgName) \(.InstalledVersion) fixed: \(.FixedVersion // "none")"' "$WORK/scan.json" | sort -u
jq -r '[.Results[] | select(.Class=="os-pkgs") | .Vulnerabilities[]? | select(.Severity=="HIGH")] | "OS HIGH: \(length) findings, \(map(.PkgName) | unique | length) packages, \(map(.VulnerabilityID) | unique | length) advisories, \(map(select((.FixedVersion // "") != "")) | length) with a fixed version, status \(map(.Status) | unique | join(" "))"' "$WORK/scan.json"
jq -r '.Results[] | select(.Class=="os-pkgs") | .Vulnerabilities[]? | select(.Severity=="HIGH") | .PkgName' "$WORK/scan.json" | sort -u > "$WORK/pkgs"
docker run --rm "$IMG" dpkg-query -W -f='${Package} ${Essential}\n' | awk 'NR==FNR {want[$1]=1; next} ($1 in want) && $2=="yes" {n++} END {print n+0, "of those packages are marked Essential"}' "$WORK/pkgs" -
CMD
jq -e '(.Results | length > 0) and ([.Results[].Vulnerabilities[]? | select((.Severity=="HIGH" or .Severity=="CRITICAL") and (.FixedVersion // "") != "")] | length == 0)' "$WORK/scan.json" >/dev/null ||
  fail "no scan result, or a HIGH or CRITICAL finding has a fixed version"

"$K" create namespace "$NS" >/dev/null 2>&1 || fail "cannot create $NS"
"$K" label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null || fail "label $NS"
"$K" apply -n "$NS" -f - >/dev/null <<'YAML' || fail "ServiceAccount and NetworkPolicy in $NS"
apiVersion: v1
kind: ServiceAccount
metadata:
  name: mlflow
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
YAML
ADMIN_PW=$(openssl rand -base64 24)
(
  umask 077
  printf '[mlflow]\ndefault_permission = NO_PERMISSIONS\ndatabase_uri = sqlite:////var/lib/mlflow-db/auth.db\nadmin_username = admin\nadmin_password = %s\n' "$ADMIN_PW" >"$WORK/basic_auth.ini"
  sed 's#/auth.db#/tracking.db#' "$WORK/basic_auth.ini" >"$WORK/shared.ini"
  printf 'sqlite:////var/lib/mlflow-db/tracking.db' >"$WORK/backend-store-uri"
)
unset ADMIN_PW
key=$(openssl rand -hex 32)
for s in mlflow-auth:basic_auth.ini mlflow-shared:shared.ini; do
  "$K" create secret generic "${s%%:*}" -n "$NS" --from-file=basic_auth.ini="$WORK/${s#*:}" \
    --from-file=backend-store-uri="$WORK/backend-store-uri" \
    --from-literal=flask-secret-key="$key" >/dev/null || fail "secret"
done

# The chapter's Deployment in the check namespace, with one thing changed (the
# gunicorn variant without Host names changes its memory limit as well).
cat >"$WORK/variant.py" <<'PY'
import sys, yaml
ns, name, change = sys.argv[2:5]
docs = list(yaml.safe_load_all(open(sys.argv[1], encoding="utf-8")))
dep = next(d for d in docs if d["kind"] == "Deployment")
dep["metadata"] = {"name": name, "namespace": ns}
dep["spec"]["selector"]["matchLabels"] = {"app.kubernetes.io/name": name}
dep["spec"]["template"]["metadata"]["labels"] = {"app.kubernetes.io/name": name}
spec = dep["spec"]["template"]["spec"]
c = spec["containers"][0]
args = c["args"][0]
if change in ("jobs-1g", "jobs-4g"):
    c["env"] = [e for e in c["env"] if e["name"] != "MLFLOW_SERVER_ENABLE_JOB_EXECUTION"]
    if change == "jobs-4g":
        c["resources"]["limits"]["memory"] = "4Gi"
elif change == "no-allowed-hosts":
    head, tail = args.split("--allowed-hosts", 1)
    args = head + "--backend-store-uri" + tail.split("--backend-store-uri", 1)[1]
elif change in ("gunicorn", "gunicorn-hosts"):
    if change == "gunicorn":
        head, tail = args.split("--allowed-hosts", 1)
        args = head + "--backend-store-uri" + tail.split("--backend-store-uri", 1)[1]
    args = args.replace("--workers 2", '--gunicorn-opts "--workers 2"')
    # Without the Host names gunicorn stays up and takes requests. At 1 GiB the
    # request command was killed (exit 137) in two of three runs, so this
    # variant gets more memory.
    if change == "gunicorn":
        c["resources"]["limits"]["memory"] = "4Gi"
elif change == "shared-db":
    next(v for v in spec["volumes"] if v["name"] == "auth")["secret"]["secretName"] = "mlflow-shared"
c["args"] = [args]
print(yaml.safe_dump(dep, sort_keys=False))
PY
# deploy NAME CHANGE
deploy() {
  python3 "$WORK/variant.py" examples/bookstore/ml/tracking/mlflow.yaml "$NS" "$1" "$2" | "$K" apply -f - &&
    "$K" rollout status "deployment/$1" -n "$NS" --timeout=300s
}
# Requests from inside the tracker's own Pod, with the Service name as Host.
cat >"$WORK/ask.py" <<'PY'
import base64, configparser, time, urllib.error, urllib.request
cfg = configparser.ConfigParser()
cfg.read("/etc/mlflow-auth/basic_auth.ini")
token = base64.b64encode(f"admin:{cfg['mlflow']['admin_password']}".encode()).decode()
base = "http://127.0.0.1:5000"
search = "/api/2.0/mlflow/experiments/search?max_results=10"
svc = "mlflow.mlflow.svc:5000"


def call(label, path, host, login=False):
    req = urllib.request.Request(base + path, headers={"Host": host})
    if login:
        req.add_header("Authorization", "Basic " + token)
    try:
        code = urllib.request.urlopen(req, timeout=10).status
    except urllib.error.HTTPError as e:
        code = e.code
    print(f"{label}: HTTP {code}")


for _ in range(90):
    try:
        urllib.request.urlopen(base + "/health", timeout=5)
        break
    except OSError:
        time.sleep(2)
else:
    raise SystemExit("the tracker did not answer /health")
call("search, Service Host, no login", search, svc)
call("search, Service Host, admin login", search, svc, login=True)
call("search, other Host, admin login", search, "other.example.com", login=True)
call("/health, other Host", "/health", "other.example.com")
call("/version, other Host", "/version", "other.example.com")
PY
ask() { "$K" exec -i -n "$NS" "deploy/$1" -- python -I - <"$WORK/ask.py"; }
# Working set as the kubelet counts it: memory in use less inactive file cache.
mem() {
  "$K" exec -n "$NS" "deploy/$1" -- python -c 'c = "/sys/fs/cgroup/"; s = dict(l.split() for l in open(c + "memory.stat")); print("working set %d MiB" % ((int(open(c + "memory.current").read()) - int(s["inactive_file"])) // 1048576))'
}
state() {
  "$K" get pod -n "$NS" -l "app.kubernetes.io/name=$1" -o jsonpath='restarts {.items[0].status.containerStatuses[0].restartCount}, last termination: {.items[0].status.containerStatuses[0].lastState.terminated.reason}, waiting: {.items[0].status.containerStatuses[0].state.waiting.reason}{"\n"}'
}

echo "## step 14b: the Host check, with --allowed-hosts and without it"
run <<'CMD'
deploy as-shipped none
ask as-shipped
deploy no-hosts no-allowed-hosts
ask no-hosts
CMD
out=$(ask as-shipped)
has "$out" '^search, Service Host, no login: HTTP 401$' "as shipped, no login is not 401"
has "$out" '^search, Service Host, admin login: HTTP 200$' "as shipped, the admin login is not 200"
has "$out" '^search, other Host, admin login: HTTP 403$' "as shipped, another Host is not 403"
out=$(ask no-hosts)
has "$out" '^search, Service Host, no login: HTTP 403$' "without --allowed-hosts, no login is not 403"
has "$out" '^search, Service Host, admin login: HTTP 403$' "without --allowed-hosts, the admin login is not 403"

echo "## step 14c: the old --gunicorn-opts option, with --allowed-hosts and without it"
run <<'CMD'
deploy gunicorn-hosts gunicorn-hosts
sleep 30
state gunicorn-hosts
"$K" logs -n "$NS" deploy/gunicorn-hosts 2>&1 | grep '^Error' | fold -s -w 78
CMD
has "$(state gunicorn-hosts)" 'last termination: Error,' "--gunicorn-opts with --allowed-hosts did not exit with an error"
has "$("$K" logs -n "$NS" deploy/gunicorn-hosts 2>&1; "$K" logs -n "$NS" deploy/gunicorn-hosts --previous 2>&1)" 'Security middleware parameters' "no security middleware error in the log"
run <<'CMD'
deploy gunicorn gunicorn
ask gunicorn
state gunicorn
"$K" logs -n "$NS" deploy/gunicorn 2>&1 | grep -E 'FutureWarning|Starting gunicorn' | sed -E 's#^.*(FutureWarning)#\1#; s#^\[[^]]*\] \[[0-9]+\] ##' | fold -s -w 78 | head -8
CMD
has "$(ask gunicorn)" '^search, Service Host, admin login: HTTP 403$' "with gunicorn alone, the Service Host is not 403"

echo "## step 14d: the server job runner, on and off, idle for two minutes"
run <<'CMD'
deploy jobs-4g jobs-4g
ask jobs-4g >/dev/null
ask as-shipped >/dev/null
sleep 120
echo "jobs on, 4 GiB limit: $(mem jobs-4g); $(state jobs-4g)"
echo "jobs off, 1 GiB limit: $(mem as-shipped); $(state as-shipped)"
CMD
has "$(state as-shipped)" '^restarts 0,' "the Pod with jobs off restarted"
run <<'CMD'
deploy jobs-1g jobs-1g
sleep 180
echo "jobs on, 1 GiB limit: $(state jobs-1g)"
CMD
has "$(state jobs-1g)" 'last termination: OOMKilled,' "the Pod with jobs on was not OOMKilled at 1 GiB"

echo "## step 14e: the auth store and the tracking store in one SQLite file"
run <<'CMD'
"$K" scale -n "$NS" deploy/jobs-1g deploy/jobs-4g deploy/no-hosts deploy/gunicorn deploy/gunicorn-hosts --replicas=0
deploy shared shared-db
sleep 90
state shared
ask shared
CMD
has "$(ask shared)" '^search, Service Host, admin login: HTTP 200$' "with one shared SQLite file, the admin login is not 200"
echo '## done'
