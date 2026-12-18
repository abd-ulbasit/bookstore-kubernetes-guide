#!/usr/bin/env bash
# Lab 15.11, alert-driven remediation with guard rails. Tier A (kind). Steps
# 6a to 6o.
#
# Run this ONLY against a kind cluster you own, or one the harness gave you:
# the script refuses to run unless the current kubectl context starts with
# kind-, and it refuses when the Docker engine is remote. It makes no cluster
# of its own. It needs kubectl, jq and docker; the node image, the images below
# and the Pod Security `restricted` default come from the cluster the guide
# builds in 00.07 (examples/security-lab/kind/cluster-restricted-default.yaml).
# It downloads no tool, so there is nothing to checksum; every image is pinned
# by digest. The cluster pulls them from public registries and nothing else
# leaves the machine. Nothing here reaches a cloud.
#
# What it shows, in the order of the transcript's step numbers (the chapter's
# own steps are 0 to 6, so these are 6a to 6o):
#   6a  three namespaces labelled restricted, and the ServiceAccounts
#   6b  a worker that exposes two metrics, with a default-deny NetworkPolicy
#   6c  the guard-rail settings (mode, rate limit, approval window, runbooks)
#       and one ServiceAccount per runbook, each with a Role for one object;
#       the receiver, which may not delete the cache, starts a Job that can
#       (the gap an admission policy has to close)
#   6d  Prometheus, Alertmanager and a small receiver (about 150 lines of
#       Python, standard library only) instead of Argo Events; the receiver's
#       decision function
#   6e  the door: no token is refused, a Pod that is not Alertmanager cannot
#       reach the receiver (both deliberate)
#   6f  an alert fires and the receiver runs the Job in dry-run mode
#   6g  the mode flips to enforce and the next page runs the Job for real
#   6h  the alert fires again and the rate limit refuses a second run
#   6i  a destructive runbook is refused until a human approves it; the
#       receiver cannot approve itself (deliberate); one approval is good for
#       one run (the second page is refused)
#   6j  the kill switch
#   6k  the audit record: immutable, appended by the receiver, never edited
#       (an edit is deliberate)
#   6l  toil counted from the audit record, Alertmanager's own counter and
#       Prometheus's ALERTS_FOR_STATE series
#   6m  the RBAC an AI triage agent would get: read only, no Secrets, no exec
#   6n  the footprint
#   6o  teardown
#
# It creates three namespaces, p15-11-ops, p15-11-app and p15-11-approvals,
# all labelled restricted for enforce, audit and warn; no step needs more.
# Every workload carries the section 1 baseline of the authoring spec. The
# cleanup deletes the three namespaces. It refuses to start if one exists.
#
# Why a receiver and not Argo Events: an EventSource and a Sensor need an
# EventBus, and with a NATS JetStream bus the Argo Events example brings up a
# StatefulSet "with 3 replicas" (the default; a JetStream bus accepts 1 replica
# too, the native NATS Streaming bus no fewer than 3), so Argo Events is 6 Pods
# with the default bus (controller, 3 bus, EventSource, Sensor) and 4 with a
# one-replica bus, before the first alert. The receiver is one Pod and the
# guard rails are visible in one function.
#
# Four steps are labelled deliberate: a webhook call with no token, a request
# from a Pod the NetworkPolicy does not allow, the receiver trying to approve
# its own destructive run, and an edit of an audit record. Nothing here is
# insecure on purpose. The run takes about 5.5 minutes on a runner, most of it
# waiting for Prometheus, Alertmanager and the repeat interval.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

OPS=p15-11-ops
APP=p15-11-app
APR=p15-11-approvals
pass=0; fail=0

check() { # check LABEL CMD: record one pass or one failure
  local label=$1; shift
  if eval "$*" >/dev/null 2>&1; then echo "check ok: $label"; pass=$((pass + 1)); else echo "check FAILED: $label"; fail=$((fail + 1)); fi
}
waitfor() { # waitfor SECONDS CMD: poll every 3 seconds
  local t=$1 i=0; shift
  until eval "$*" >/dev/null 2>&1; do i=$((i + 3)); [ "$i" -ge "$t" ] && { echo "timed out after ${t}s: $*"; return 1; }; sleep 3; done
}
count() { # count LABELSELECTOR: audit records that match
  kubectl get cm -n "$OPS" -l "app.kubernetes.io/name=remediation-audit,$1" --no-headers 2>/dev/null | wc -l | tr -d ' '
}
failed_requests() { # Alertmanager's count of failed webhook requests; 0 when the series is absent
  kubectl exec -n "$OPS" deploy/alertmanager -- wget -q -O- http://localhost:9093/metrics |
    awk '$1 == "alertmanager_notification_requests_failed_total{integration=\"webhook\"}" {s += $2} END {print s + 0}'
}
requests() { # Alertmanager's own count of webhook requests
  kubectl exec -n "$OPS" deploy/alertmanager -- wget -q -O- http://localhost:9093/metrics |
    awk '$1 == "alertmanager_notification_requests_total{integration=\"webhook\"}" {print $2}'
}

episodes() { # episodes ALERTNAME: episodes in the last hour, from Prometheus (with a long "for", a pending run counts too)
  local q='sum by (alertname) (changes(ALERTS_FOR_STATE[1h]) + 1)'
  kubectl exec -n "$OPS" deploy/prometheus -- wget -q -O- "http://localhost:9090/api/v1/query?query=$(jq -rn --arg q "$q" '$q | @uri')" |
    jq -r --arg n "$1" '.data.result[] | select(.metric.alertname == $n) | .value[1]'
}

# ---- guards -----------------------------------------------------------------
for t in kubectl jq docker; do command -v "$t" >/dev/null 2>&1 || { echo "needs $t" >&2; exit 2; }; done
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in kind-*) ;; *) echo "the context is '$ctx', not a kind- cluster; refusing to go on" >&2; exit 2 ;; esac
if kubectl get ns -o name 2>/dev/null | grep -q '^namespace/p15-11-'; then echo "a p15-11-* namespace already exists; refusing to go on" >&2; exit 2; fi

work=$(mktemp -d)
cleanup() { kubectl delete ns "$OPS" "$APP" "$APR" --ignore-not-found --wait=false >/dev/null 2>&1; rm -rf "$work"; }
trap cleanup EXIT
export OPS APP APR work

# ---- pins -------------------------------------------------------------------
# busybox 1.36, python 3.14-alpine, kubectl v1.37.2, Prometheus v3.17.0 and
# Alertmanager v0.35.1: the tag is in a comment where the digest is used.

KUBECTL_IMAGE="registry.k8s.io/kubectl:v1.37.2@sha256:fe049faa65ae483ac200009a949a68fa4c9985daea12c9cb1195c9c7965301fc"
export KUBECTL_IMAGE

# ---- 6a ---------------------------------------------------------------------
echo '## step 6a: three namespaces at restricted, and a ServiceAccount for every workload'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container before the lab: {{.MemUsage}} memory' "$NODE"
CMD
run <<'CMD'
kubectl config current-context
for ns in p15-11-ops p15-11-app p15-11-approvals; do
  kubectl create namespace "$ns"
  kubectl label namespace "$ns" pod-security.kubernetes.io/enforce=restricted \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
done
kubectl get ns -L pod-security.kubernetes.io/enforce | grep 'NAME\|p15-11'
CMD
run <<'CMD'
for p in "p15-11-app worker" "p15-11-ops prometheus" "p15-11-ops alertmanager" "p15-11-ops receiver" \
         "p15-11-ops remediate-restart" "p15-11-ops remediate-reset-cache"; do
  set -- $p
  printf 'apiVersion: v1\nkind: ServiceAccount\nmetadata: {name: %s, namespace: %s}\nautomountServiceAccountToken: false\n' "$2" "$1" | kubectl apply -f -
done
CMD

# ---- 6b ---------------------------------------------------------------------
echo '## step 6b: a worker with two metrics, and a default-deny NetworkPolicy in front of it'
cat > "$work/worker.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: worker-cache-index, namespace: p15-11-app}
data: {index: "a derived index that takes hours to rebuild in production"}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: worker, namespace: p15-11-app}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: worker}}
  template:
    metadata: {labels: {app.kubernetes.io/name: worker}}
    spec:
      serviceAccountName: worker
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: docker.io/library/busybox:1.36@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
          command: ["sh", "-c"]
          args:
            - |
              mkdir -p /tmp/www
              printf 'app_queue_depth 0\napp_cache_corrupt 0\n' > /tmp/www/metrics
              exec httpd -f -p 8080 -h /tmp/www
          ports: [{containerPort: 8080}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
            - {name: index, mountPath: /index, readOnly: true}
      volumes:
        - {name: tmp, emptyDir: {}}
        - name: index
          configMap: {name: worker-cache-index, optional: true}
---
apiVersion: v1
kind: Service
metadata: {name: worker, namespace: p15-11-app}
spec:
  selector: {app.kubernetes.io/name: worker}
  ports: [{port: 8080, targetPort: 8080}]
YAML
run <<'CMD'
kubectl apply -f "$work/worker.yaml"
kubectl rollout status deployment/worker -n p15-11-app --timeout=180s
CMD
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p15-11-app}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-prometheus-to-worker, namespace: p15-11-app}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: worker}}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: p15-11-ops}}
          podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny-ingress, namespace: p15-11-ops}
spec: {podSelector: {}, policyTypes: [Ingress]}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-alertmanager-to-receiver, namespace: p15-11-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: receiver}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: alertmanager}}}]
      ports: [{port: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-prometheus-to-alertmanager, namespace: p15-11-ops}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: alertmanager}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app.kubernetes.io/name: prometheus}}}]
      ports: [{port: 9093}]
YAML
CMD

# ---- 6c ---------------------------------------------------------------------
echo '## step 6c: the guard-rail settings, one ServiceAccount per runbook, and what each may do'
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: remediation-config, namespace: p15-11-ops}
data:
  mode: dry-run            # dry-run, enforce, or anything else: off
  rateLimitSeconds: "600"  # one executed run per runbook in this window
  approvalSeconds: "900"   # a human approval is good for this long
  runbooks: |
    {"WorkerQueueStuck": {"id": "restart-worker", "destructive": false,
       "serviceAccount": "remediate-restart",
       "args": ["patch", "deployment/worker", "-n", "p15-11-app", "--type", "merge", "-p",
                "{\"spec\": {\"template\": {\"metadata\": {\"annotations\": {\"kubectl.kubernetes.io/restartedAt\": \"@NOW@\"}}}}}"]},
     "WorkerCacheCorrupt": {"id": "reset-cache", "destructive": true,
       "serviceAccount": "remediate-reset-cache",
       "args": ["delete", "configmap/worker-cache-index", "-n", "p15-11-app", "--ignore-not-found"]}}
YAML
CMD
# Each runbook runs as its own ServiceAccount, with a Role for one object.
run <<'CMD'
kubectl create role restart-worker -n p15-11-app --verb=get,patch --resource=deployments.apps --resource-name=worker
kubectl create rolebinding restart-worker -n p15-11-app --role=restart-worker --serviceaccount=p15-11-ops:remediate-restart
kubectl create role reset-cache -n p15-11-app --verb=get,delete --resource=configmaps --resource-name=worker-cache-index
kubectl create rolebinding reset-cache -n p15-11-app --role=reset-cache --serviceaccount=p15-11-ops:remediate-reset-cache
CMD
# The receiver creates Jobs and audit records and reads its settings. It
# cannot update or delete anything, so it cannot rewrite its own history. It
# may only read approvals; the approver, a human identity, may only create them.
run <<'CMD'
kubectl create role receiver-audit -n p15-11-ops --verb=create,list --resource=configmaps
kubectl create role receiver-config -n p15-11-ops --verb=get --resource=configmaps --resource-name=remediation-config
kubectl create role receiver-jobs -n p15-11-ops --verb=create --resource=jobs.batch
for r in receiver-audit receiver-config receiver-jobs; do
  kubectl create rolebinding $r -n p15-11-ops --role=$r --serviceaccount=p15-11-ops:receiver
done
kubectl create role approvals-read -n p15-11-approvals --verb=get --resource=configmaps
kubectl create rolebinding approvals-read -n p15-11-approvals --role=approvals-read --serviceaccount=p15-11-ops:receiver
kubectl create role approver -n p15-11-approvals --verb=create,get --resource=configmaps
kubectl create rolebinding approver -n p15-11-approvals --role=approver --user=p15-11-approver
CMD
run <<'CMD'
R=system:serviceaccount:p15-11-ops
for q in "patch deployment/worker -n p15-11-app --as=$R:remediate-restart" \
         "delete deployment/worker -n p15-11-app --as=$R:remediate-restart" \
         "get secrets -n p15-11-app --as=$R:remediate-restart" \
         "delete configmap/worker-cache-index -n p15-11-app --as=$R:remediate-reset-cache" \
         "patch deployment/worker -n p15-11-app --as=$R:remediate-reset-cache" \
         "create jobs -n p15-11-ops --as=$R:receiver" \
         "delete configmap/worker-cache-index -n p15-11-app --as=$R:receiver" \
         "update configmaps -n p15-11-ops --as=$R:receiver" \
         "delete configmaps -n p15-11-ops --as=$R:receiver" \
         "create configmaps -n p15-11-approvals --as=$R:receiver" \
         "create configmaps -n p15-11-approvals --as=p15-11-approver" \
         "create jobs -n p15-11-ops --as=p15-11-approver"; do
  printf '%s: ' "$q"; kubectl auth can-i $q
done
CMD
check 'the restart runbook can patch the worker and nothing else' '[ "$(kubectl auth can-i patch deployment/worker -n $APP --as=system:serviceaccount:$OPS:remediate-restart)" = yes ] && [ "$(kubectl auth can-i delete deployment/worker -n $APP --as=system:serviceaccount:$OPS:remediate-restart)" = no ]'
check 'the receiver cannot update or delete a ConfigMap' '[ "$(kubectl auth can-i update configmaps -n $OPS --as=system:serviceaccount:$OPS:receiver)" = no ] && [ "$(kubectl auth can-i delete configmaps -n $OPS --as=system:serviceaccount:$OPS:receiver)" = no ]'
# The gap: create on Jobs lets the receiver run a Pod as any ServiceAccount in
# its namespace. The probe only asks what that ServiceAccount may do.
echo '## the gap: the receiver cannot delete the cache, and can start a Pod that can'
run <<'CMD'
kubectl create -f - --as=system:serviceaccount:p15-11-ops:receiver <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: escalation-probe, namespace: p15-11-ops}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 60
  template:
    spec:
      restartPolicy: Never
      serviceAccountName: remediate-reset-cache
      automountServiceAccountToken: true
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: kubectl
          image: $KUBECTL_IMAGE
          args: [auth, can-i, delete, configmap/worker-cache-index, -n, p15-11-app]
          env: [{name: HOME, value: /tmp}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
YAML
kubectl wait -n p15-11-ops --for=condition=complete job/escalation-probe --timeout=120s >/dev/null && echo "the probe Job completed"
echo "the Pod that the receiver started, asked whether it may delete the cache: $(kubectl logs -n p15-11-ops job/escalation-probe)"
CMD
check 'the receiver cannot delete the cache itself, and a Job it creates runs as a ServiceAccount that can' '[ "$(kubectl auth can-i delete configmap/worker-cache-index -n $APP --as=system:serviceaccount:$OPS:receiver)" = no ] && [ "$(kubectl logs -n $OPS job/escalation-probe)" = yes ]'
echo

# ---- 6d ---------------------------------------------------------------------
echo '## step 6d: Prometheus, Alertmanager and a small receiver'
cat > "$work/receiver.py" <<'PY'
"""Alertmanager webhook receiver: one remediation Job per alert, with guard rails.

Standard library only. It never runs a fix itself: it decides, writes an audit
record, and starts a Job under a ServiceAccount made for that one runbook.
"""
import hmac, json, os, secrets, ssl, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
API = os.environ.get("API_URL") or "https://%s:%s" % (os.environ["KUBERNETES_SERVICE_HOST"], os.environ["KUBERNETES_SERVICE_PORT"])
CTX = ssl.create_default_context(cafile=SA + "/ca.crt") if API.startswith("https") else None
NS = os.environ["OPS_NAMESPACE"]
APPROVALS = os.environ["APPROVALS_NAMESPACE"]
IMAGE = os.environ["KUBECTL_IMAGE"]
TOKEN = open(os.environ.get("WEBHOOK_TOKEN_FILE", "/etc/receiver/token")).read().strip()
AUDIT = "app.kubernetes.io/name=remediation-audit"


def api(method, path, body=None):
    try:
        bearer = open(SA + "/token").read().strip()
    except OSError:
        bearer = "none"
    req = urllib.request.Request(API + path, method=method, headers={"Authorization": "Bearer " + bearer, "Content-Type": "application/json"},
                                 data=None if body is None else json.dumps(body).encode())
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=10) as r:
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def epoch(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()


def config():
    """Read the guard-rail settings on every request; any doubt means off."""
    st, cm = api("GET", "/api/v1/namespaces/%s/configmaps/remediation-config" % NS)
    off = {"mode": "off", "rateLimitSeconds": 600, "approvalSeconds": 900, "runbooks": {}}
    try:
        d = cm["data"]
        return {"mode": d["mode"], "rateLimitSeconds": int(d["rateLimitSeconds"]),
                "approvalSeconds": int(d["approvalSeconds"]), "runbooks": json.loads(d["runbooks"])} if st == 200 else off
    except (KeyError, ValueError):
        return off


def audit(rec):
    """Append one immutable ConfigMap. The receiver may create, never change."""
    rec["time"] = iso(time.time())
    name = "audit-%s-%s" % (time.strftime("%Y%m%d-%H%M%S", time.gmtime()), secrets.token_hex(2))
    labels = {"app.kubernetes.io/name": "remediation-audit", "runbook": rec["runbook"], "outcome": rec["outcome"]}
    api("POST", "/api/v1/namespaces/%s/configmaps" % NS, {"apiVersion": "v1", "kind": "ConfigMap", "immutable": True,
        "metadata": {"name": name, "labels": labels}, "data": {"record": json.dumps(rec, sort_keys=True)}})
    print(json.dumps(rec, sort_keys=True), flush=True)


def last_executed(runbook, window):
    sel = urllib.parse.quote("%s,runbook=%s,outcome=executed" % (AUDIT, runbook))
    st, lst = api("GET", "/api/v1/namespaces/%s/configmaps?labelSelector=%s" % (NS, sel))
    times = [epoch(json.loads(i["data"]["record"])["time"]) for i in lst.get("items", [])]
    return max(times) if times and time.time() - max(times) < window else None


def approval(runbook, fingerprint, ttl):
    """A human approves by creating this ConfigMap, which this ServiceAccount cannot.
    An approval is good for one run: an executed record carries its uid."""
    name = "approve-%s-%s" % (runbook, fingerprint)
    st, cm = api("GET", "/api/v1/namespaces/%s/configmaps/%s" % (APPROVALS, name))
    uid = cm.get("metadata", {}).get("uid", "") if st == 200 else ""
    if st != 200 or time.time() - epoch(cm["metadata"]["creationTimestamp"]) >= ttl or cm.get("data", {}).get("runbook") != runbook:
        return name, uid, "missing"
    sel = urllib.parse.quote("%s,runbook=%s,outcome=executed" % (AUDIT, runbook))
    st, lst = api("GET", "/api/v1/namespaces/%s/configmaps?labelSelector=%s" % (NS, sel))
    used = [i for i in lst.get("items", []) if json.loads(i["data"]["record"]).get("approvalUid") == uid]
    return name, uid, "used" if used else "fresh"


def start_job(runbook, spec, dry_run):
    name = "rem-%s-%s" % (runbook, secrets.token_hex(3))
    args = [a.replace("@NOW@", iso(time.time())) for a in spec["args"]] + (["--dry-run=server"] if dry_run else [])
    ctr = {"name": "kubectl", "image": IMAGE, "args": args, "env": [{"name": "HOME", "value": "/tmp"}],
           "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"]}},
           "resources": {"requests": {"cpu": "10m", "memory": "32Mi"}, "limits": {"memory": "128Mi"}},
           "volumeMounts": [{"name": "tmp", "mountPath": "/tmp"}]}
    pod = {"restartPolicy": "Never", "serviceAccountName": spec["serviceAccount"], "automountServiceAccountToken": True,
           "securityContext": {"runAsNonRoot": True, "runAsUser": 65532, "runAsGroup": 65532, "seccompProfile": {"type": "RuntimeDefault"}},
           "containers": [ctr], "volumes": [{"name": "tmp", "emptyDir": {}}]}
    labels = {"app.kubernetes.io/name": "remediation", "runbook": runbook, "dry-run": str(dry_run).lower()}
    st, _ = api("POST", "/apis/batch/v1/namespaces/%s/jobs" % NS, {"apiVersion": "batch/v1", "kind": "Job",
        "metadata": {"name": name, "labels": labels},
        "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 120, "ttlSecondsAfterFinished": 900,
                 "template": {"metadata": {"labels": labels}, "spec": pod}}})
    return name if st == 201 else None


def decide(alert, cfg):
    name, fp = alert["labels"].get("alertname", ""), alert.get("fingerprint", "")
    spec = cfg["runbooks"].get(name)
    rec = {"alertname": name, "fingerprint": fp, "mode": cfg["mode"], "runbook": spec["id"] if spec else "none"}
    if spec is None:
        rec.update(outcome="ignored", reason="no runbook for this alert")
    elif cfg["mode"] == "dry-run":
        rec.update(outcome="dry-run", reason="mode is dry-run", job=start_job(spec["id"], spec, True))
    elif cfg["mode"] != "enforce":
        rec.update(outcome="refused-kill-switch", reason="mode is %s" % cfg["mode"])
    elif last_executed(spec["id"], cfg["rateLimitSeconds"]):
        rec.update(outcome="refused-rate-limit", reason="one run per %ss for this runbook" % cfg["rateLimitSeconds"])
    else:
        state = "fresh"
        if spec["destructive"]:
            rec["approval"], rec["approvalUid"], state = approval(spec["id"], fp, cfg["approvalSeconds"])
        if state == "fresh":
            rec.update(outcome="executed", reason="guards passed", job=start_job(spec["id"], spec, False))
        elif state == "used":
            rec.update(outcome="refused-approval-used", reason="that approval already ran once")
        else:
            rec.update(outcome="refused-no-approval", reason="destructive runbook, no fresh approval")
    if rec["outcome"] in ("dry-run", "executed") and not rec.get("job"):
        rec.update(outcome="error", reason="the Job was not created")
    audit(rec)
    return rec


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.reply(200 if self.path == "/healthz" else 404, {})

    def do_POST(self):
        if self.path != "/alert":
            return self.reply(404, {})
        if not hmac.compare_digest(self.headers.get("Authorization", ""), "Bearer " + TOKEN):
            return self.reply(401, {"error": "missing or wrong bearer token"})
        size = int(self.headers.get("Content-Length", "0"))
        if size > 1000000:
            return self.reply(413, {})
        try:
            payload = json.loads(self.rfile.read(size))
            alerts = payload.get("alerts", [])
        except ValueError:
            return self.reply(400, {})
        print(json.dumps({"posted": {"status": payload.get("status"), "alerts": len(alerts), "firing": sum(a.get("status") == "firing" for a in alerts)}}), flush=True)
        cfg = config()
        self.reply(200, [decide(a, cfg) for a in alerts if a.get("status") == "firing"])

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    HTTPServer(("", int(os.environ.get("PORT", "8080"))), Handler).serve_forever()
PY
TOKEN=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
export TOKEN
run <<'CMD'
kubectl create secret generic webhook-token -n p15-11-ops --from-literal=token="$TOKEN"
kubectl create configmap receiver-code -n p15-11-ops --from-file=receiver.py="$work/receiver.py"
CMD
run <<'CMD'
sed -n '/^def decide/,/^class Handler/p' "$work/receiver.py" | sed '$d'
CMD
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata: {name: prometheus-config, namespace: p15-11-ops}
data:
  prometheus.yml: |
    global: {scrape_interval: 5s, evaluation_interval: 5s}  # lab speed; use 30s to 1m in production
    rule_files: [/etc/prometheus/rules.yml]
    alerting:
      alertmanagers:
        - static_configs: [{targets: ["alertmanager.p15-11-ops.svc:9093"]}]
    scrape_configs:
      - job_name: worker
        fallback_scrape_protocol: PrometheusText0.0.4   # busybox httpd sends no metrics Content-Type
        static_configs: [{targets: ["worker.p15-11-app.svc:8080"]}]
  rules.yml: |
    groups:
      - name: worker
        rules:
          - alert: WorkerQueueStuck
            expr: app_queue_depth > 100
            for: 5s
            labels: {severity: page}
          - alert: WorkerCacheCorrupt
            expr: app_cache_corrupt == 1
            for: 5s
            labels: {severity: page}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: alertmanager-config, namespace: p15-11-ops}
data:
  alertmanager.yml: |
    route:
      receiver: remediation
      group_by: [alertname]
      group_wait: 2s         # lab speed
      group_interval: 5s
      repeat_interval: 60s   # a page that is still firing is sent again
    receivers:
      - name: remediation
        webhook_configs:
          - url: http://receiver.p15-11-ops.svc.cluster.local:8080/alert
            send_resolved: false
            http_config:
              authorization: {type: Bearer, credentials_file: /etc/alertmanager-secret/token}
YAML
CMD
cat > "$work/stack.yaml" <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: prometheus, namespace: p15-11-ops}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: prometheus}}
  template:
    metadata: {labels: {app.kubernetes.io/name: prometheus}}
    spec:
      serviceAccountName: prometheus
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: prometheus
          image: quay.io/prometheus/prometheus:v3.17.0@sha256:6f3b8b7ead4fb2d146b89503b5d244ee51dfa58316badee0fabbbca78c141438
          args:
            - --config.file=/etc/prometheus/prometheus.yml
            - --storage.tsdb.path=/prometheus
            - --storage.tsdb.retention.time=1h
            - --rules.alert.resend-delay=15s
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 96Mi}
            limits: {memory: 256Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/prometheus, readOnly: true}
            - {name: data, mountPath: /prometheus}
      volumes:
        - {name: config, configMap: {name: prometheus-config}}
        - {name: data, emptyDir: {}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: alertmanager, namespace: p15-11-ops}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: alertmanager}}
  template:
    metadata: {labels: {app.kubernetes.io/name: alertmanager}}
    spec:
      serviceAccountName: alertmanager
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: alertmanager
          image: quay.io/prometheus/alertmanager:v0.35.1@sha256:03d4e362b9948eee910802ddac55f9175b320862a2de1fdef5206c3213875a09
          args:
            - --config.file=/etc/alertmanager/alertmanager.yml
            - --storage.path=/alertmanager
            - --cluster.listen-address=
          ports: [{containerPort: 9093}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: config, mountPath: /etc/alertmanager, readOnly: true}
            - {name: token, mountPath: /etc/alertmanager-secret, readOnly: true}
            - {name: data, mountPath: /alertmanager}
      volumes:
        - {name: config, configMap: {name: alertmanager-config}}
        - {name: token, secret: {secretName: webhook-token}}
        - {name: data, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: alertmanager, namespace: p15-11-ops}
spec:
  selector: {app.kubernetes.io/name: alertmanager}
  ports: [{port: 9093, targetPort: 9093}]
YAML
run <<'CMD'
kubectl apply -f "$work/stack.yaml"
CMD
run <<'CMD'
kubectl apply -f - <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: receiver, namespace: p15-11-ops}
spec:
  replicas: 1
  selector: {matchLabels: {app.kubernetes.io/name: receiver}}
  template:
    metadata: {labels: {app.kubernetes.io/name: receiver}}
    spec:
      serviceAccountName: receiver
      automountServiceAccountToken: true   # it calls the API; this ServiceAccount is its own
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: receiver
          image: docker.io/library/python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
          command: ["python", "-u", "/app/receiver.py"]
          env:
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: OPS_NAMESPACE, value: p15-11-ops}
            - {name: APPROVALS_NAMESPACE, value: p15-11-approvals}
            - {name: KUBECTL_IMAGE, value: "registry.k8s.io/kubectl:v1.37.2@sha256:fe049faa65ae483ac200009a949a68fa4c9985daea12c9cb1195c9c7965301fc"}
          ports: [{containerPort: 8080}]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 24Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: code, mountPath: /app, readOnly: true}
            - {name: token, mountPath: /etc/receiver, readOnly: true}
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: code, configMap: {name: receiver-code}}
        - {name: token, secret: {secretName: webhook-token}}
        - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata: {name: receiver, namespace: p15-11-ops}
spec:
  selector: {app.kubernetes.io/name: receiver}
  ports: [{port: 8080, targetPort: 8080}]
YAML
CMD
run <<'CMD'
for d in prometheus alertmanager receiver; do kubectl rollout status deployment/$d -n p15-11-ops --timeout=240s; done
waitfor 90 'kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz' && echo "the receiver answers"
CMD
check 'Prometheus, Alertmanager and the receiver are available' 'for d in prometheus alertmanager receiver; do kubectl rollout status deployment/$d -n $OPS --timeout=30s || exit 1; done'

# ---- 6e ---------------------------------------------------------------------
echo '## step 6e: the door to the receiver (the next two commands are deliberate refusals)'
run <<'CMD'
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz
CMD
echo '## deliberate: a call with no token'
run <<'CMD'
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -S -q -O- --post-data='{"alerts":[]}' http://receiver.p15-11-ops.svc.cluster.local:8080/alert
CMD
echo '## deliberate: a Pod that is not Alertmanager (the worker, in another namespace)'
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- wget -q -T 3 -O- http://receiver.p15-11-ops.svc.cluster.local:8080/healthz
CMD
run <<'CMD'
kubectl exec -n p15-11-ops deploy/alertmanager -- sh -c 'wget -q -O- --header "Authorization: Bearer $(cat /etc/alertmanager-secret/token)" --post-data="{\"alerts\":[]}" http://receiver.p15-11-ops.svc.cluster.local:8080/alert'
CMD
check 'a call with no token is refused with 401' 'kubectl exec -n $OPS deploy/alertmanager -- wget -S -q -O- --post-data="{\"alerts\":[]}" http://receiver.$OPS.svc.cluster.local:8080/alert 2>&1 | grep -q 401'
check 'the worker Pod cannot reach the receiver' '! kubectl exec -n $APP deploy/worker -- wget -q -T 3 -O- http://receiver.$OPS.svc.cluster.local:8080/healthz'
check 'Alertmanager can reach the receiver' 'kubectl exec -n $OPS deploy/alertmanager -- wget -q -O- http://receiver.$OPS.svc.cluster.local:8080/healthz'
echo

# ---- 6f ---------------------------------------------------------------------
echo '## step 6f: an alert fires, and the Job runs in dry-run mode'
run <<'CMD'
kubectl get configmap remediation-config -n p15-11-ops -o jsonpath='mode={.data.mode}{"\n"}'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
CMD
run <<'CMD'
waitfor 150 '[ "$(count outcome=dry-run)" -ge 1 ]' && echo "the receiver wrote a dry-run record"
CMD
run <<'CMD'
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/api/v2/alerts | jq -r '.[] | .labels.alertname + " " + .status.state'
CMD
run <<'CMD'
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=restart-worker,dry-run=true --timeout=90s >/dev/null && echo "the dry-run Job completed"
kubectl logs -n p15-11-ops -l runbook=restart-worker,dry-run=true
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=dry-run -o json | jq -r '.items[0].data.record | fromjson | del(.time, .job, .fingerprint)'
kubectl get job -n p15-11-ops -l runbook=restart-worker,dry-run=true -o json | jq -c '.items[0].spec.template.spec | {sa: .serviceAccountName, dryRunArgs: [.containers[0].args[] | select(startswith("--dry-run"))]}'
kubectl get deployment worker -n p15-11-app -o json | jq -c '.spec.template.metadata.annotations'
CMD
check 'dry-run: the Job carries --dry-run=server, and the Deployment has no restart annotation' '[ "$(kubectl get deployment worker -n $APP -o json | jq -c .spec.template.metadata.annotations)" = null ] && kubectl get job -n $OPS -l runbook=restart-worker,dry-run=true -o json | jq -e ".items[0].spec.template.spec.containers[0].args | index(\"--dry-run=server\")"'

# ---- 6g ---------------------------------------------------------------------
echo '## step 6g: the mode flips to enforce, and the next page runs the Job for real'
run <<'CMD'
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"mode":"enforce"}}'
CMD
run <<'CMD'
waitfor 180 '[ "$(count outcome=executed,runbook=restart-worker)" -ge 1 ]' && echo "the receiver wrote an executed record"
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=restart-worker,dry-run=false --timeout=90s >/dev/null && echo "the Job completed"
kubectl logs -n p15-11-ops -l runbook=restart-worker,dry-run=false
kubectl get job -n p15-11-ops -l runbook=restart-worker,dry-run=false -o json | jq -c '.items[0].spec.template.spec | {sa: .serviceAccountName, dryRunArgs: [.containers[0].args[] | select(startswith("--dry-run"))]}'
CMD
run <<'CMD'
kubectl rollout status deployment/worker -n p15-11-app --timeout=120s
kubectl get deployment worker -n p15-11-app -o json | jq -c '.spec.template.metadata.annotations | keys'
CMD
run <<'CMD'
waitfor 90 '[ "$(kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/api/v2/alerts | jq length)" = 0 ]' && echo "the alert resolved: the new Pod reports a queue depth of 0"
CMD
check 'enforce: the Deployment carries a restart annotation and one real Job ran' '[ "$(kubectl get deployment worker -n $APP -o json | jq -c ".spec.template.metadata.annotations | keys")" = "[\"kubectl.kubernetes.io/restartedAt\"]" ] && [ "$(kubectl get jobs -n $OPS -l runbook=restart-worker,dry-run=false --no-headers | wc -l | tr -d " ")" = 1 ]'
echo

# ---- 6h ---------------------------------------------------------------------
echo '## step 6h: the alert fires again, and the rate limit refuses a second run'
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-rate-limit)" -ge 1 ]' && echo "the receiver wrote a refused-rate-limit record"
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=refused-rate-limit -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
echo "real restart Jobs so far: $(kubectl get jobs -n p15-11-ops -l runbook=restart-worker,dry-run=false --no-headers | wc -l | tr -d ' ')"
CMD
check 'the rate limit refused a second run and no second real Job exists' '[ "$(count outcome=refused-rate-limit)" -ge 1 ] && [ "$(kubectl get jobs -n $OPS -l runbook=restart-worker,dry-run=false --no-headers | wc -l | tr -d " ")" = 1 ]'
echo
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 0\napp_cache_corrupt 0\n' > /tmp/www/metrics"
CMD

# ---- 6i ---------------------------------------------------------------------
echo '## step 6i: a destructive runbook waits for a human'
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 0\napp_cache_corrupt 1\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-no-approval)" -ge 1 ]' && echo "the receiver refused: no approval"
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=refused-no-approval -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint, .approvalUid)'
kubectl get configmap worker-cache-index -n p15-11-app -o name
CMD
APPROVAL=$(kubectl get cm -n "$OPS" -l outcome=refused-no-approval -o json | jq -r '.items | sort_by(.metadata.creationTimestamp) | last | .data.record | fromjson | .approval')
export APPROVAL
echo '## deliberate: the receiver tries to approve its own run'
run <<'CMD'
kubectl create configmap "$APPROVAL" -n p15-11-approvals --from-literal=runbook=reset-cache --as=system:serviceaccount:p15-11-ops:receiver
CMD
run <<'CMD'
kubectl create configmap "$APPROVAL" -n p15-11-approvals --from-literal=runbook=reset-cache \
  --from-literal=reason="index confirmed corrupt by the on-call, rebuild is acceptable" --as=p15-11-approver
CMD
run <<'CMD'
waitfor 180 '[ "$(count outcome=executed,runbook=reset-cache)" -ge 1 ]' && echo "the receiver wrote an executed record for reset-cache"
kubectl wait -n p15-11-ops --for=condition=complete job -l runbook=reset-cache,dry-run=false --timeout=90s >/dev/null && echo "the Job completed"
kubectl logs -n p15-11-ops -l runbook=reset-cache,dry-run=false
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=executed,runbook=reset-cache -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint, .job)'
kubectl get configmap worker-cache-index -n p15-11-app
CMD
check 'the destructive run was refused first, ran after the approval, and the index is gone' '[ "$(count outcome=refused-no-approval)" -ge 1 ] && [ "$(count outcome=executed,runbook=reset-cache)" -ge 1 ] && ! kubectl get configmap worker-cache-index -n $APP'
echo '## deliberate: another page on the same approval (the rate limit is set to 5 seconds for this step, which stands in for the 10 minutes passing)'
run <<'CMD'
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"rateLimitSeconds":"5"}}'
waitfor 180 '[ "$(count outcome=refused-approval-used)" -ge 1 ]' && echo "the receiver refused: the approval was already used"
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"rateLimitSeconds":"600"}}'
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=refused-approval-used -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
echo "real reset-cache Jobs: $(kubectl get jobs -n p15-11-ops -l runbook=reset-cache,dry-run=false --no-headers | wc -l | tr -d ' ')"
CMD
check 'an approval is good for one run: the second page was refused and no second reset-cache Job exists' '[ "$(count outcome=refused-approval-used)" -ge 1 ] && [ "$(kubectl get jobs -n $OPS -l runbook=reset-cache,dry-run=false --no-headers | wc -l | tr -d " ")" = 1 ] && [ "$(kubectl get cm -n $OPS -l outcome=executed,runbook=reset-cache -o json | jq -r ".items[0].data.record | fromjson | .approvalUid")" = "$(kubectl get cm -n $OPS -l outcome=refused-approval-used -o json | jq -r ".items[0].data.record | fromjson | .approvalUid")" ]'
echo
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 0\napp_cache_corrupt 0\n' > /tmp/www/metrics"
CMD

# ---- 6j ---------------------------------------------------------------------
echo '## step 6j: the kill switch'
run <<'CMD'
kubectl patch configmap remediation-config -n p15-11-ops --type merge -p '{"data":{"mode":"off"}}'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 900\napp_cache_corrupt 0\n' > /tmp/www/metrics"
waitfor 180 '[ "$(count outcome=refused-kill-switch)" -ge 1 ]' && echo "the receiver wrote a refused-kill-switch record"
CMD
run <<'CMD'
kubectl get cm -n p15-11-ops -l outcome=refused-kill-switch -o json | jq -r '.items[0].data.record | fromjson | del(.time, .fingerprint)'
CMD
check 'with the mode off the page was refused' '[ "$(count outcome=refused-kill-switch)" -ge 1 ]'
echo
run <<'CMD'
kubectl exec -n p15-11-app deploy/worker -- sh -c "printf 'app_queue_depth 0\napp_cache_corrupt 0\n' > /tmp/www/metrics"
CMD

# ---- 6k ---------------------------------------------------------------------
echo '## step 6k: the audit record'
A=$(kubectl get cm -n "$OPS" -l outcome=executed,runbook=restart-worker -o jsonpath='{.items[0].metadata.name}')
export A
run <<'CMD'
kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit -o json |
  jq -r '.items | sort_by(.data.record | fromjson | .time) | .[] | .data.record | fromjson | .alertname + "  " + .mode + "  " + .outcome'
CMD
echo '## deliberate: an edit of an audit record'
run <<'CMD'
kubectl patch configmap "$A" -n p15-11-ops --type merge -p '{"data":{"record":"{}"}}'
CMD
check 'an audit record cannot be edited' '! kubectl patch configmap "$A" -n $OPS --type merge -p "{\"data\":{\"record\":\"{}\"}}"'
echo

# ---- 6l ---------------------------------------------------------------------
echo '## step 6l: toil, counted from the record'
run <<'CMD'
kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit -o json |
  jq -r '[.items[].data.record | fromjson] | group_by(.alertname + " " + .outcome)[] | "\(.[0].alertname) \(.[0].outcome) \(length)"'
CMD
run <<'CMD'
kubectl logs -n p15-11-ops deploy/receiver | grep '"posted"' | sort | uniq -c
kubectl exec -n p15-11-ops deploy/alertmanager -- wget -q -O- http://localhost:9093/metrics | grep -E '^alertmanager_notification(s|_requests)(_failed)?_total\{integration="webhook"' | grep -v ' 0$'
echo "audit records: $(kubectl get cm -n p15-11-ops -l app.kubernetes.io/name=remediation-audit --no-headers | wc -l | tr -d ' ')"
E=$(kubectl get cm -n p15-11-ops -l outcome=executed --no-headers | wc -l | tr -d ' ')
echo "runs by the automation: $E; minutes saved at 10 minutes a manual run (an assumption, not a measurement): $((E * 10))"
CMD
run <<'CMD'
Q='sum by (alertname) (changes(ALERTS_FOR_STATE[1h]) + 1)'
kubectl exec -n p15-11-ops deploy/prometheus -- wget -q -O- "http://localhost:9090/api/v1/query?query=$(jq -rn --arg q "$Q" '$q | @uri')" |
  jq -r '.data.result[] | "\(.metric.alertname) episodes: \(.value[1])"'
CMD
check 'Prometheus counts episodes per alert from ALERTS_FOR_STATE' '[ "$(episodes WorkerQueueStuck)" -ge 2 ] && [ "$(episodes WorkerCacheCorrupt)" -ge 1 ]'
check 'every webhook request Alertmanager made reached the receiver, and none failed' '[ "$(kubectl logs -n $OPS deploy/receiver | grep "\"posted\"" | grep -vc "\"status\": null")" = "$(requests)" ] && [ "$(failed_requests)" = 0 ]'
echo

# ---- 6m ---------------------------------------------------------------------
echo '## step 6m: the RBAC an AI triage agent would get'
run <<'CMD'
kubectl create serviceaccount triage -n p15-11-app
kubectl patch serviceaccount triage -n p15-11-app -p '{"automountServiceAccountToken": false}'
kubectl create role triage-read-only -n p15-11-app --verb=get,list,watch \
  --resource=pods,pods/log,events,services,deployments.apps,replicasets.apps
kubectl create rolebinding triage-read-only -n p15-11-app --role=triage-read-only --serviceaccount=p15-11-app:triage
CMD
run <<'CMD'
T=system:serviceaccount:p15-11-app:triage
for q in "get pods" "get pods/log" "list events" "get deployments" "get secrets" "get configmaps" "create pods/exec" "delete pods" "patch deployments"; do
  printf '%s: ' "$q"; kubectl auth can-i $q -n p15-11-app --as=$T
done
CMD
check 'the triage identity reads Pods and logs, and reads no Secret, runs no exec, changes nothing' '[ "$(kubectl auth can-i get pods/log -n $APP --as=system:serviceaccount:$APP:triage)" = yes ] && [ "$(kubectl auth can-i get secrets -n $APP --as=system:serviceaccount:$APP:triage)" = no ] && [ "$(kubectl auth can-i create pods/exec -n $APP --as=system:serviceaccount:$APP:triage)" = no ] && [ "$(kubectl auth can-i delete pods -n $APP --as=system:serviceaccount:$APP:triage)" = no ]'
echo

# ---- 6n ---------------------------------------------------------------------
echo '## step 6n: the footprint'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true  # the host's memory pressure; Linux only
CMD
run <<'CMD'
for p in "p15-11-ops prometheus" "p15-11-ops alertmanager" "p15-11-ops receiver" "p15-11-app worker"; do
  set -- $p
  kubectl exec -n $1 deploy/$2 -- cat /sys/fs/cgroup/memory.current | awk -v n="$2" '{printf "%s: %.0f MiB\n", n, $1 / 1048576}'
done
CMD

# ---- 6o ---------------------------------------------------------------------
echo '## step 6o: tear down what the lab created'
run <<'CMD'
kubectl delete namespace p15-11-ops p15-11-app p15-11-approvals --wait=true
kubectl get ns --no-headers | grep -c '^p15-11-'
CMD

echo "## done: $pass checks passed, $fail failed"
if [ -n "${LAB_SUMMARY:-}" ]; then echo "15.11 remediation: $pass checks passed, $fail failed" >> "$LAB_SUMMARY"; fi
[ "$fail" = 0 ]
