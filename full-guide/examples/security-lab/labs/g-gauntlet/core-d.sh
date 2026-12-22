# Appendix G gauntlet, recording pack core-d: traffic during change. Three
# scenarios of the core pack. Sourced by g-gauntlet.sh (every g-gauntlet/*.sh
# except lib.sh, base.sh and smoke.sh). It defines functions and registrations
# only; nothing runs at source time.
#
#   22  pdb-blocks-drain         15 min  A node drain that never finishes
#   23  rollout-502-no-prestop   30 min  Errors during a rolling restart
#   24  grpc-one-backend         25 min  Uneven load across gRPC backends
#
# Chapters they rest on: 22 on 06.05 (a budget set to the replica count, step 3)
# and 19.04 (--disable-eviction skips the budget); 23 on 06.05 (a rolling restart
# measured through an ingress, step 7), 01.02 (grace period against preStop) and
# 02.02 (the endpoint controller drops a terminating Pod); 24 on 02.08 (one
# channel against a ClusterIP, step 5, and MaxConnectionAge, step 8).
#
# What this file creates.
#   Scenario 22. Namespace g-s22 (made by prep, restricted, with the ServiceAccount
#   app and the default-deny NetworkPolicy plus the allows of g_ns). Prep applies
#   the Deployment web (three replicas of a busybox httpd, pinned to the worker).
#   Inject adds the PodDisruptionBudget web (minAvailable 3). The symptom drains
#   the worker with a 30 s timeout, so the worker stays cordoned until the reader
#   uncordons it.
#   Scenario 23. Namespaces g-s23 (restricted, g_ns) and g-s23-edge (restricted,
#   g_ns_open: no NetworkPolicy, because Traefik must reach the API server and the
#   app Pods, and the load Pod must reach Traefik; the reason is an annotation).
#   Prep installs Traefik, chart 42.2.0 (the pin of 06.05), into g-s23-edge, the
#   ConfigMap app (the small Python server of 06.05: it listens 4 s after it
#   starts and drains on SIGTERM), the Service web, the Ingress web and a
#   NetworkPolicy that lets g-s23-edge reach port 8080 of the app. The cluster-
#   scoped objects of the chart (ClusterRole, ClusterRoleBinding, IngressClass) are
#   labelled as prep objects. Traefik's access log is on for status 400 to 599.
#   Inject applies the Deployment web (four replicas, a
#   2 s grace period, no readiness probe, no preStop). The symptom and the check
#   run a fortio Pod (load) in g-s23-edge.
#   Scenario 24. Namespace g-s24 (restricted, g_ns) with one added NetworkPolicy
#   (allow-https-egress: TCP 443 to any address, because each Pod installs
#   grpcio from hashed wheels when it starts, as 02.08 step 3 does; the
#   default-deny policy of g_ns stays). Prep applies the ConfigMap code. Inject
#   applies the Deployments grpc (three replicas) and lg (the client) and the
#   Service grpc. MAX_AGE_MS is unset.
#   No node files, no containers outside the cluster, no privileged namespace.
#
# Baseline. Every Pod this file applies carries the section 1 baseline of
# docs/security-first-authoring.md (non-root, read-only root, no capabilities,
# RuntimeDefault seccomp, no token, resources, /tmp emptyDir, the ServiceAccount
# app). The exceptions: Traefik, from the chart, mounts its ServiceAccount token
# because it watches the Ingresses it routes (06.05 makes the same choice), and
# g-s23-edge and the pip egress of g-s24 are open as described above. None of the
# three faults is a baseline setting. Scenario 23's fault is the missing readiness
# probe, the missing preStop and the 2 s grace period; scenario 24's is a server
# that never ends a connection; scenario 22's is the budget.
#
# Pins. Third-party images are pinned by digest (below). The Traefik chart is
# checked against the digest in the chart repository's index before helm sees it
# (a mismatch stops the prep, and with it the setup).
#
# Naming: a helper of this file starts with the scenario's prefix (s22_, s23_,
# s24_) or core_d_; a variable starts with CORE_D_.

readonly CORE_D_PY_HTTP=python@sha256:03d49e06b761277805c529646a538515c22d7b1e2240fc62b704b0e027a2ae2e # 3.14.11-slim (06.05)
readonly CORE_D_PY_GRPC=python@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7 # 3.13-slim (02.08)
readonly CORE_D_FORTIO=fortio/fortio@sha256:516a4d9369652532ce85c1a7bb7893478fb8deb8f984df01d0a7cd7bcc3afeec # 1.77.0 (06.05)
readonly CORE_D_TRAEFIK_TAG=v3.7.16@sha256:1336e85aaed293bd63d005086e0dd013b04078b26aaeb1c18b26a2f928af7e65
readonly CORE_D_CHART_V=42.2.0
readonly CORE_D_CHART_SHA=03ec772e0caab39f3d265db14014f56832ab420da98d6210f83d3ef908c077e5
readonly CORE_D_HOST=zd.example.test

g_register 22 core pdb-blocks-drain 15 "A node drain that never finishes"
g_register 23 core rollout-502-no-prestop 30 "Errors during a rolling restart"
g_register 24 core grpc-one-backend 25 "Uneven load across gRPC backends"

# --- shared helpers --------------------------------------------------------------------

# core_d_complete NS DEPLOY: the rollout is done: the current generation is
# observed and every replica is updated, ready, available and the only one.
core_d_complete() {
  local s gen obs rep tot upd rdy av
  s=$(kubectl -n "$1" get deploy "$2" -o jsonpath='{.metadata.generation}|{.status.observedGeneration}|{.spec.replicas}|{.status.replicas}|{.status.updatedReplicas}|{.status.readyReplicas}|{.status.availableReplicas}' 2>/dev/null) || return 1
  IFS='|' read -r gen obs rep tot upd rdy av <<<"$s"
  [ -n "$gen" ] && [ "$gen" = "$obs" ] && [ "$rep" = "$tot" ] && [ "$rep" = "$upd" ] && [ "$rep" = "$rdy" ] && [ "$rep" = "$av" ]
}

# core_d_pull NODE IMAGE: pull an image into a node now, so an inject does not wait for it.
core_d_pull() { docker exec "$(g_node "$1")" crictl pull "$2" >/dev/null 2>&1; }

# --- scenario 22: a budget that allows no disruption ----------------------------------

s22_ready() { core_d_complete g-s22 web; }
s22_pdb_blocking() { [ "$(kubectl -n g-s22 get pdb web -o jsonpath='{.status.disruptionsAllowed}|{.status.currentHealthy}' 2>/dev/null)" = "0|3" ]; }
s22_pdb_allowed() { [ "$(kubectl -n g-s22 get pdb web -o jsonpath='{.status.disruptionsAllowed}' 2>/dev/null || echo 0)" -ge 1 ] 2>/dev/null; }
# True when the budget's spec leaves room to lose a Pod: minAvailable below the
# replica count, or maxUnavailable of at least 1. Percentages are read as such.
s22_floor_ok() {
  local mn mx r
  mn=$(kubectl -n g-s22 get pdb web -o jsonpath='{.spec.minAvailable}' 2>/dev/null) || return 1
  mx=$(kubectl -n g-s22 get pdb web -o jsonpath='{.spec.maxUnavailable}' 2>/dev/null)
  r=$(kubectl -n g-s22 get deploy web -o jsonpath='{.spec.replicas}' 2>/dev/null)
  kubectl -n g-s22 get pdb web >/dev/null 2>&1 || return 1
  case "$mn" in
    '') ;;
    *%) [ "${mn%\%}" -lt 100 ] 2>/dev/null && return 0 ;;
    *) [ "$mn" -lt "$r" ] 2>/dev/null && return 0 ;;
  esac
  case "$mx" in
    '') ;;
    *%) [ "${mx%\%}" -ge 1 ] 2>/dev/null && return 0 ;;
    *) [ "$mx" -ge 1 ] 2>/dev/null && return 0 ;;
  esac
  return 1
}
# Waits for the controller to publish the new allowance, but only when the spec
# already allows one; fails at once while the budget is still full.
s22_allowed_soon() { s22_floor_ok && g_wait 40 s22_pdb_allowed; }
s22_schedulable() { [ -z "$(kubectl get node "$G_NODE_WK" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)" ]; }
s22_three_ready() { [ "$(kubectl -n g-s22 get deploy web -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 3 ]; }

s22_prep() {
  g_ns 22 >/dev/null || return 1
  g_apply 22 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s22}
spec:
  replicas: 3
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      nodeSelector: {kubernetes.io/hostname: $G_NODE_WK}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: app
          image: $G_BUSYBOX
          command: ["sh", "-c", "mkdir -p /tmp/www && echo web-ok > /tmp/www/index.html && exec httpd -f -p 8080 -h /tmp/www"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /, port: 8080}, periodSeconds: 2}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 10m, memory: 8Mi}
            limits: {memory: 32Mi}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
      volumes:
        - {name: tmp, emptyDir: {}}
YAML
  kubectl -n g-s22 rollout status deployment/web --timeout=180s >/dev/null
}

s22_inject() {
  g_wait 120 s22_ready || return 1
  g_apply 22 >/dev/null <<'YAML' || return 1
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web, namespace: g-s22}
spec:
  minAvailable: 3
  selector: {matchLabels: {app: web}}
YAML
  g_wait 60 s22_pdb_blocking
}

s22_symptom() {
  g_say "Draining the worker for maintenance does not finish."
  g_each <<'CMD'
kubectl drain pg-gauntlet-worker --ignore-daemonsets --delete-emptydir-data --timeout=30s 2>&1 | tail -n 3
kubectl get nodes
CMD
}

s22_check() {
  g_check 'the budget leaves room to lose a Pod' s22_floor_ok
  g_check 'the budget allows a disruption now' s22_allowed_soon
  g_check 'the worker is schedulable' s22_schedulable
  g_check 'web has three ready replicas' g_wait 60 s22_three_ready
  g_check_result
}

s22_reset() {
  kubectl -n g-s22 delete pdb -l 'gauntlet.example/scenario=22,!gauntlet.example/prep' --ignore-not-found --timeout=60s
  kubectl uncordon "$G_NODE_WK"
  # A reader may have drained again and evicted a Pod: the Deployment replaces it
  # once the worker takes Pods again.
  kubectl -n g-s22 rollout status deployment/web --timeout=180s
}

# --- scenario 23: a rolling restart that drops requests ----------------------------

s23_app_yaml() {   # the Deployment with the fault: grace 2, no probe, no preStop
  cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s23, labels: {app: web}}
spec:
  replicas: 4
  selector: {matchLabels: {app: web}}
  strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 1, maxUnavailable: 1}}
  template:
    metadata: {labels: {app: web, role: backend}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      terminationGracePeriodSeconds: 2
      containers:
        - name: app
          image: $CORE_D_PY_HTTP
          command: [python, -B, /app/app.py]
          env: [{name: START_DELAY, value: "4"}, {name: POD, valueFrom: {fieldRef: {fieldPath: metadata.name}}}]
          ports: [{containerPort: 8080}]
          resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 64Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: app, mountPath: /app, readOnly: true}, {name: tmp, mountPath: /tmp}]
      volumes: [{name: app, configMap: {name: app}}, {name: tmp, emptyDir: {}}]
YAML
}

# The fortio Pod "load": 100 requests a second for SECONDS through the ingress.
# It runs on the control plane, so the worker's Pods are the only ones that roll.
s23_load_start() {
  kubectl -n g-s23-edge delete pod load --ignore-not-found --now >/dev/null 2>&1
  g_apply 23 >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: load, namespace: g-s23-edge, labels: {role: client}}
spec:
  restartPolicy: Never
  serviceAccountName: app
  automountServiceAccountToken: false
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $CORE_D_FORTIO
      command: [/usr/bin/fortio]
      args: [load, -stdclient, -qps, "100", -c, "8", -t, "${1}s", -timeout, 20s, -allow-initial-errors, -quiet, -H, "Host: $CORE_D_HOST", "http://traefik.g-s23-edge.svc/"]
      resources: {requests: {cpu: 50m, memory: 32Mi}, limits: {memory: 128Mi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: tmp, mountPath: /tmp}]
  volumes: [{name: tmp, emptyDir: {}}]
YAML
}
s23_load_done() { case "$(kubectl -n g-s23-edge get pod load -o jsonpath='{.status.phase}' 2>/dev/null)" in Succeeded|Failed) return 0 ;; *) return 1 ;; esac; }
s23_load_running() { [ "$(kubectl -n g-s23-edge get pod load -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ]; }
s23_load_wait() { g_wait 180 s23_load_done; }
# The status counts of the finished load Pod, as fortio prints them.
s23_counts() { kubectl -n g-s23-edge logs load | grep -E '^(Code|All done)' | sed 's/ [0-9.]* ms avg.*//'; }

s23_route_ok() { g_probe g-s23-edge route-probe "$G_BUSYBOX" wget -q -T 5 -O - --header "Host: $CORE_D_HOST" http://traefik.g-s23-edge.svc/ | grep -q web; }
s23_complete() { core_d_complete g-s23 web; }

s23_prep() {
  local w="$G_HOME/work/23" idx pub got
  mkdir -p "$w"
  g_ns 23 >/dev/null || return 1
  g_ns_open 23 edge "Traefik reaches the API server and the app Pods, and the load Pod reaches Traefik" >/dev/null || return 1
  # The chart, checked against the digest in the chart repository's index before helm sees it.
  curl -fsSL --retry 3 -o "$w/traefik.tgz" "https://traefik.github.io/charts/traefik/traefik-$CORE_D_CHART_V.tgz" || { echo "traefik chart: download failed"; return 1; }
  got=$(g_sha256 "$w/traefik.tgz")
  idx=$(curl -fsSL --retry 3 https://traefik.github.io/charts/index.yaml) || { echo "traefik chart: index download failed"; return 1; }
  pub=$(printf '%s\n' "$idx" | awk -v v="    version: $CORE_D_CHART_V" '/^    digest:/{d=$2} $0==v{print d; exit}')
  if [ "$got" = "$CORE_D_CHART_SHA" ] && [ "$pub" = "$CORE_D_CHART_SHA" ]; then
    echo "traefik chart $CORE_D_CHART_V: sha256 ${got:0:16}... matches the pin and the published index"
  else
    echo "traefik chart: CHECKSUM MISMATCH"; rm -f "$w/traefik.tgz"; return 1
  fi
  cat >"$w/app.py" <<'PY'
# A small HTTP server that behaves like a well-written service: on SIGTERM it
# stops accepting, closes idle connections, finishes the requests in flight and
# exits.  /healthz: readiness.  /: the Pod name.  /slow?s=N: answer after N s.
# /stream?s=N: N one-second chunks (a generation).  /reset: close with a RST.
import os, signal, socket, struct, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
POD = os.environ.get("POD", "?")
conns, draining, done, srv = {}, threading.Event(), threading.Event(), None
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def setup(self): super().setup(); conns[self.connection] = False
    def finish(self):
        try: super().finish()
        finally: conns.pop(self.connection, None)
    def chunk(self, s):
        b = s.encode(); self.wfile.write(b"%x\r\n%s\r\n" % (len(b), b)); self.wfile.flush()
    def do_GET(self):
        conns[self.connection] = True
        try:
            path, _, q = self.path.partition("?"); n = float(q.partition("=")[2] or 0)
            if path == "/reset":
                self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.connection.close(); self.close_connection = True
            elif path == "/stream":
                print("stream start", flush=True)
                self.send_response(200); self.send_header("Transfer-Encoding", "chunked"); self.end_headers(); self.wfile.flush()
                for i in range(int(n)): time.sleep(1); self.chunk("tick %d\n" % i)
                self.chunk("done " + POD + "\n"); self.wfile.write(b"0\r\n\r\n")
                print("stream done", flush=True)
            else:
                if path == "/slow": time.sleep(n)
                b = (POD + "\n").encode(); self.send_response(200); self.send_header("Content-Length", str(len(b)))
                if draining.is_set(): self.send_header("Connection", "close"); self.close_connection = True
                self.end_headers(); self.wfile.write(b)
        except OSError: self.close_connection = True
        finally: conns[self.connection] = False
class S(ThreadingHTTPServer): request_queue_size = 128
def drain(*_):
    def go():
        draining.set(); print("SIGTERM: %d connection(s) open, %d busy" % (len(conns), sum(conns.values())), flush=True)
        if srv: srv.shutdown(); srv.socket.close()
        while conns:
            for c, busy in list(conns.items()):
                if not busy:
                    try: c.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
            time.sleep(0.2)
        print("drained, exiting", flush=True); done.set()
    threading.Thread(target=go).start()
signal.signal(signal.SIGTERM, drain)
time.sleep(float(os.environ.get("START_DELAY", "0")))
srv = S(("", 8080), H)
srv.serve_forever()
done.wait()
PY
  kubectl -n g-s23 create configmap app --from-file=app.py="$w/app.py" --dry-run=client -o yaml | g_apply 23 >/dev/null || return 1
  g_apply 23 >/dev/null <<YAML || return 1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-edge, namespace: g-s23}
spec:
  podSelector: {matchLabels: {role: backend}}
  policyTypes: [Ingress]
  ingress:
    - from: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: g-s23-edge}}}]
      ports: [{port: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: g-s23}
spec: {selector: {app: web}, ports: [{port: 80, targetPort: 8080}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: web, namespace: g-s23}
spec:
  ingressClassName: traefik
  rules: [{host: $CORE_D_HOST, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: web, port: {number: 80}}}}]}}]
YAML
  cat >"$w/traefik-values.yaml" <<YAML
image:
  tag: $CORE_D_TRAEFIK_TAG
ingressClass: {enabled: true, name: traefik, isDefaultClass: false}
providers:
  kubernetesIngress: {ingressClass: traefik, namespaces: [g-s23]}
  kubernetesCRD: {enabled: false}
  kubernetesGateway: {enabled: false}
gateway: {enabled: false}
accessLog: {enabled: true, format: json, filters: {statusCodes: "400-599"}}
additionalArguments: ["--serverstransport.forwardingtimeouts.responseheadertimeout=2s"]
service: {spec: {type: ClusterIP}}
resources: {requests: {cpu: 100m, memory: 64Mi}, limits: {memory: 256Mi}}
nodeSelector: {node-role.kubernetes.io/control-plane: ""}
tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
YAML
  core_d_pull cp "$CORE_D_FORTIO"
  core_d_pull worker "$CORE_D_PY_HTTP"
  g_helm upgrade --install traefik "$w/traefik.tgz" --namespace g-s23-edge -f "$w/traefik-values.yaml" --wait --timeout 4m || return 1
  # The chart's objects carry the scenario and prep labels, so the known-good check
  # knows prep made them.
  g_helm get manifest traefik -n g-s23-edge | kubectl label -n g-s23-edge -f - --overwrite gauntlet.example/scenario=23 gauntlet.example/prep=true >/dev/null 2>&1
  kubectl -n g-s23-edge rollout status deploy/traefik --timeout=120s >/dev/null
}

s23_inject() {
  s23_app_yaml | g_apply 23 >/dev/null || return 1
  g_wait 180 s23_complete || return 1
  g_wait 120 s23_route_ok
}

s23_symptom() {
  g_say "During a deploy of web in g-s23 a small fraction of the requests that go through the ingress fail (a fraction of a percent, not most of them)."
  g_say "The harness starts a load Pod (100 requests a second for 60 seconds, through Traefik) and restarts the Deployment while it runs."
  s23_load_start 60 || return 1
  g_wait 90 s23_load_running
  sleep 8
  g_run <<'CMD'
kubectl rollout restart deploy/web -n g-s23
CMD
  g_run <<'CMD'
kubectl rollout status deploy/web -n g-s23 --timeout=180s | tail -n 1
CMD
  s23_load_wait
  g_run <<'CMD'
kubectl logs load -n g-s23-edge | grep -E '^(Code|All done)' | sed 's/ [0-9.]* ms avg.*//'
CMD
}

# The three settings the fix needs, read from the Deployment.
s23_probe_set() { [ -n "$(kubectl -n g-s23 get deploy web -o jsonpath='{.spec.template.spec.containers[0].readinessProbe}' 2>/dev/null)" ]; }
s23_sleep() { kubectl -n g-s23 get deploy web -o jsonpath='{.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}' 2>/dev/null; }
s23_prestop_set() { local s; s=$(s23_sleep); [ -n "$s" ] && [ "$s" -ge 1 ] 2>/dev/null; }
s23_grace_over_sleep() {
  local s g; s=$(s23_sleep); g=$(kubectl -n g-s23 get deploy web -o jsonpath='{.spec.template.spec.terminationGracePeriodSeconds}' 2>/dev/null)
  [ -n "$s" ] && [ -n "$g" ] && [ "$g" -gt "$s" ] 2>/dev/null
}
s23_structural() { s23_probe_set && s23_prestop_set && s23_grace_over_sleep; }
# The rollout of the fix has finished and the Pods are Ready; fails at once while a setting is missing.
s23_rolled() { s23_structural && g_wait 150 s23_complete; }

s23_check() {
  local c total ok
  g_check 'the Pods have a readiness probe' s23_probe_set
  g_check 'the Pods have a preStop sleep' s23_prestop_set
  g_check 'the grace period is longer than the sleep' s23_grace_over_sleep
  g_check 'the Deployment has rolled out with every Pod Ready' s23_rolled
  # The measurement is printed and does not decide the result. A blind round shows no description, so it is skipped there.
  if [ "$G_FAILS" -eq 0 ] && [ "$(g_state_get blind)" != yes ]; then
    s23_load_start 60 >/dev/null && g_wait 90 s23_load_running
    sleep 8
    kubectl -n g-s23 rollout restart deploy/web >/dev/null 2>&1
    kubectl -n g-s23 rollout status deploy/web --timeout=180s >/dev/null 2>&1
    s23_load_wait
    c=$(s23_counts)
    total=$(printf '%s\n' "$c" | awk '/^All done/{print $3}')
    ok=$(printf '%s\n' "$c" | awk '$1=="Code" && $2=="200"{print $4}')
    echo "restart under 100 requests a second for 60 s: ${ok:-0} of ${total:-?} answered 200 (printed, not part of the result)"
    kubectl -n g-s23-edge delete pod load --ignore-not-found --now >/dev/null 2>&1
  fi
  g_check_result
}

s23_reset() {
  kubectl -n g-s23-edge delete pod -l 'gauntlet.example/scenario=23,!gauntlet.example/prep' --ignore-not-found --now --timeout=60s
  kubectl -n g-s23 delete deployment -l 'gauntlet.example/scenario=23,!gauntlet.example/prep' --ignore-not-found --timeout=60s
  kubectl -n g-s23 wait --for=delete pod -l app=web --timeout=90s
  return 0
}

# --- scenario 24: one gRPC channel, one backend -------------------------------------

# s24_deploy NAME REPLICAS SCRIPT: one Deployment with the section 1 baseline. The
# Pod installs grpcio from hashed wheels in an init container (02.08 step 3), then
# runs SCRIPT, or sleeps (the client).
s24_deploy() {
  local name=$1 rep=$2 script=$3 port=50051 cmd probe="" role=server
  cmd="[python, -u, /code/$script]"
  probe="readinessProbe: {tcpSocket: {port: $port}, periodSeconds: 2}"
  [ "$script" = none ] && { cmd="[sleep, infinity]"; probe=""; role=client; }
  g_apply 24 >/dev/null <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $name, namespace: g-s24}
spec:
  replicas: $rep
  selector: {matchLabels: {app: $name}}
  template:
    metadata:
      labels: {app: $name, role: $role}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      initContainers:
        - name: pip
          image: $CORE_D_PY_GRPC
          command: [python, -m, pip, install, --disable-pip-version-check, --no-cache-dir, '--only-binary=:all:', --require-hashes, --target, /pylib, -r, /code/requirements.txt]
          env: [{name: HOME, value: /tmp}]
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {memory: 256Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: pylib, mountPath: /pylib}, {name: code, mountPath: /code}]
      containers:
        - name: app
          image: $CORE_D_PY_GRPC
          command: $cmd
          env:
            - {name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}
            - {name: PYTHONPATH, value: /pylib}
          ports: [{containerPort: $port}]
          $probe
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          resources: {requests: {cpu: 20m, memory: 48Mi}, limits: {memory: 192Mi}}
          volumeMounts: [{name: tmp, mountPath: /tmp}, {name: pylib, mountPath: /pylib}, {name: code, mountPath: /code}]
      volumes:
        - {name: tmp, emptyDir: {}}
        - {name: pylib, emptyDir: {}}
        - {name: code, configMap: {name: code}}
YAML
}

s24_complete() { core_d_complete g-s24 grpc && core_d_complete g-s24 lg; }
s24_client_works() { kubectl -n g-s24 exec deploy/lg -c app -- python -u /code/lg.py grpc-one grpc:50051 3; }
# Forty seconds of calls on one channel, tallied in 5 s windows; the client's last line
# says how many distinct Pods led a window.
s24_windows() { kubectl -n g-s24 exec deploy/lg -c app -- python -u /code/lg.py grpc-age grpc:50051 40; }
s24_spread() {
  local out
  out=$(s24_windows 2>&1) || return 1
  case "$out" in *"distinct top Pods: "[2-9]*) return 0 ;; *) return 1 ;; esac
}
# The client and the servers have finished rolling; fails at once if the Deployments are gone.
s24_settled() { kubectl -n g-s24 get deploy grpc lg >/dev/null 2>&1 && g_wait 240 s24_complete && g_wait 60 s24_client_works; }

s24_prep() {
  local w="$G_HOME/work/24"
  mkdir -p "$w/code"
  g_ns 24 >/dev/null || return 1
  cat >"$w/code/requirements.txt" <<'TXT'
grpcio==1.86.0 --hash=sha256:a7d969459deb815cbb8e2a3c3a445df1836c55c32f2a94f208bb09c9ce8d4580 --hash=sha256:7142c2f150e6196367fc85ad83b5b56c9bdef987bd05eecadf7f112d93e43f76
typing-extensions==4.16.0 --hash=sha256:481caa481374e813c1b176ada14e97f1f67a4539ce9cfeb3f350d78d6370c2e8
TXT
  cat >"$w/code/srv_grpc.py" <<'PY'
# A gRPC server with no generated code: one unary method that answers with the Pod's name.
import os, threading
from concurrent import futures
import grpc
pod, age = os.environ["POD_NAME"], int(os.environ.get("MAX_AGE_MS", "0"))
who = lambda req, ctx: pod.encode()
opts = [("grpc.max_connection_age_ms", age), ("grpc.max_connection_age_grace_ms", 5000)] if age else []
srv = grpc.server(futures.ThreadPoolExecutor(8), options=opts)
srv.add_generic_rpc_handlers((grpc.method_handlers_generic_handler("demo.Whoami", {"Who": grpc.unary_unary_rpc_method_handler(who)}),))
srv.add_insecure_port("0.0.0.0:50051"); srv.start(); srv.wait_for_termination()
PY
  cat >"$w/code/lg.py" <<'PY'
# The client: gRPC callers that open one channel (grpc-one), a channel per call
# (grpc-many), or one channel for a number of seconds tallied in 5 s windows (grpc-age).
import collections, sys, time
def fmt(c): return ", ".join("%s: %d" % kv for kv in sorted(c.items()))
def chan(target):
    import grpc
    return grpc.insecure_channel(target)
def who(ch): return ch.unary_unary("/demo.Whoami/Who")(b"", timeout=10, wait_for_ready=True).decode()
a = sys.argv[1:]
if a[0] == "grpc-one": print(fmt(collections.Counter(who(c) for c in [chan(a[1])] for _ in range(int(a[2])))))
elif a[0] == "grpc-many": print(fmt(collections.Counter(who(chan(a[1])) for _ in range(int(a[2])))))
elif a[0] == "grpc-age":
    c, t0, win = chan(a[1]), time.time(), collections.defaultdict(collections.Counter)
    while time.time() - t0 < int(a[2]): win[int((time.time() - t0) // 5)][who(c)] += 1; time.sleep(0.1)
    for w in sorted(win): print("%3d-%3ds  %s" % (w * 5, w * 5 + 5, fmt(win[w])))
    print("distinct top Pods: %d" % len({max(win[w].items(), key=lambda kv: kv[1])[0] for w in win}))
PY
  kubectl -n g-s24 create configmap code --from-file="$w/code" --dry-run=client -o yaml | g_apply 24 >/dev/null || return 1
  g_apply 24 >/dev/null <<'YAML' || return 1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-https-egress, namespace: g-s24}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to: [{ipBlock: {cidr: 0.0.0.0/0}}]
      ports: [{protocol: TCP, port: 443}]
YAML
  core_d_pull worker "$CORE_D_PY_GRPC"
}

s24_inject() {
  s24_deploy grpc 3 srv_grpc.py || return 1
  s24_deploy lg 1 none || return 1
  g_apply 24 >/dev/null <<'YAML' || return 1
apiVersion: v1
kind: Service
metadata: {name: grpc, namespace: g-s24}
spec:
  selector: {app: grpc}
  ports: [{name: grpc, port: 50051, targetPort: 50051, appProtocol: kubernetes.io/h2c}]
YAML
  g_wait 240 s24_complete || return 1
  g_wait 60 s24_client_works
}

s24_symptom() {
  g_say "A client holds one gRPC channel to the Service grpc in g-s24 and makes 300 calls. The server has three replicas."
  g_each <<'CMD'
kubectl get pods -n g-s24 -l app=grpc
kubectl exec -n g-s24 deploy/lg -c app -- python -u /code/lg.py grpc-one grpc:50051 300
CMD
}

s24_check() {
  g_check 'the servers and the client are rolled out' s24_settled
  g_check 'calls on one channel reach at least two Pods over 40 seconds' s24_spread
  g_check_result
}

s24_reset() {
  kubectl -n g-s24 delete deployment,service -l 'gauntlet.example/scenario=24,!gauntlet.example/prep' --ignore-not-found --timeout=90s
  kubectl -n g-s24 wait --for=delete pod --all --timeout=90s
  return 0
}
