# Appendix G gauntlet, the framework's own test fixture: two scenarios of the
# core pack, written the way a pack engineer writes theirs. Sourced by
# g-gauntlet.sh only when G_SMOKE=1 (g-gauntlet-smoke.sh sets it), and then it
# is the only scenario file loaded, so these numbers never clash with the pack
# files that use them for real.
#
#   2   scheduler-down          10 min  Scheduler down: Pods stay Pending with no events
#   13  svc-selector-mismatch   10 min  A Service selector that matches no Pod
#
# Chapters they rest on: 19.05 (the scheduler's manifest moved out) and 08.03
# with 02.02 (a Service selector against Pod labels).
#
# What this file creates. Namespaces g-s02 and g-s13 (made by prep, restricted,
# each with the ServiceAccount "app" and the default-deny NetworkPolicy plus the
# allows of g_ns). Scenario 2 moves the kube-scheduler manifest on the control
# plane and applies one Pod (pending-demo) in g-s02. Scenario 13 applies a
# Deployment (web, two replicas of a busybox httpd) and a Service in g-s13.
# Every Pod carries the section 1 baseline. There are no privileged namespaces
# and no add-ons. The one setting that is the fault is the Service selector of
# scenario 13 (app: Web against app: web); the scheduler fault is a missing
# static Pod manifest.
#
# Naming: a helper function of this file starts with the scenario's prefix
# (s02_, s13_) or with the file's stem (smoke_); a variable starts with SMOKE_.

readonly SMOKE_SCHED=/etc/kubernetes/manifests/kube-scheduler.yaml

g_register 2 core scheduler-down 10 "Scheduler down: Pods stay Pending with no events"
g_register 13 core svc-selector-mismatch 10 "A Service selector that matches no Pod"

# smoke_pod_yaml NS NAME: a Pod that sleeps, with the section 1 baseline.
smoke_pod_yaml() {
  cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1, labels: {app: $2}}
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    runAsGroup: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: app
      image: $G_BUSYBOX
      command: ["sleep", "3600"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 10m, memory: 8Mi}
        limits: {memory: 16Mi}
      volumeMounts:
        - {name: tmp, mountPath: /tmp}
  volumes:
    - {name: tmp, emptyDir: {}}
YAML
}

# --- scenario 2: the scheduler's manifest is gone ---------------------------------

s02_scheduler_running() { [ -n "$(docker exec "$G_NODE_CP" crictl ps --name kube-scheduler -q)" ]; }
s02_scheduler_gone() { ! s02_scheduler_running; }
# True while the manifest is in place and the kubelet is starting the scheduler;
# false at once while the manifest is missing, so a check before the fix does not wait.
s02_scheduler_soon() { docker exec "$G_NODE_CP" test -f "$SMOKE_SCHED" && g_wait 60 s02_scheduler_running; }
s02_pod_unscheduled() { [ "$(kubectl -n g-s02 get pod pending-demo -o jsonpath='{.status.phase}{.spec.nodeName}')" = Pending ]; }
s02_pod_ready_now() { [ "$(kubectl -n g-s02 get pod pending-demo -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
s02_no_events() { [ -z "$(kubectl -n g-s02 get events -o name)" ]; }
s02_lease_moves() {
  local a b
  a=$(kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.renewTime}'); sleep 3
  b=$(kubectl -n kube-system get lease kube-scheduler -o jsonpath='{.spec.renewTime}')
  [ -n "$b" ] && [ "$a" != "$b" ]
}
# The test Pod reaches Ready; fails at once while no scheduler runs, so a check
# before the fix does not wait.
s02_pod_ready() { s02_scheduler_soon && g_wait 90 s02_pod_ready_now; }
s02_scheduled_by_default() { s02_scheduler_soon && g_wait 30 sh -c "kubectl -n g-s02 get events --field-selector reason=Scheduled -o jsonpath='{.items[*].reportingComponent}{.items[*].source.component}' | grep -q default-scheduler"; }
s02_lease() { s02_scheduler_soon && g_wait 60 s02_lease_moves; }

s02_prep() { g_ns 02 >/dev/null && g_save_node 02 cp "$SMOKE_SCHED"; }

s02_inject() {
  g_nexec cp mv "$SMOKE_SCHED" /root/kube-scheduler.yaml || return 1
  g_wait 120 s02_scheduler_gone || return 1
  # Events of an earlier round stay for an hour; the symptom needs an empty list.
  kubectl -n g-s02 delete events --all >/dev/null 2>&1
  smoke_pod_yaml g-s02 pending-demo | g_apply 02 >/dev/null || return 1
  g_wait 60 s02_pod_unscheduled || return 1
  sleep 10
  s02_no_events
}

s02_symptom() {
  g_say "A new Pod in the namespace g-s02 stays Pending."
  g_each <<'CMD'
kubectl -n g-s02 get pod pending-demo -o wide
kubectl -n g-s02 describe pod pending-demo | sed -n '/^Events:/,$p'
CMD
}

s02_check() {
  g_check 'the test Pod is Ready' s02_pod_ready
  g_check 'the default scheduler scheduled it' s02_scheduled_by_default
  g_check 'the scheduler Lease is renewed' s02_lease
  g_check_result
}

s02_reset() {
  g_restore_node 02 cp "$SMOKE_SCHED"
  g_nexec cp rm -f /root/kube-scheduler.yaml
  kubectl -n g-s02 delete pod -l 'gauntlet.example/scenario=02,!gauntlet.example/prep' --now --ignore-not-found
  kubectl -n g-s02 delete events --all >/dev/null 2>&1
  g_wait 120 s02_scheduler_running && g_wait 90 s02_lease_moves
}

# --- scenario 13: a Service whose selector matches no Pod ---------------------------

s13_ready_endpoints() { [ "$(kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{"\n"}{end}' | grep -c true)" -ge 2 ]; }
s13_no_endpoints() { [ -z "$(kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{.items[*].endpoints[*].addresses}')" ]; }
s13_probe_ok() { g_probe g-s13 check-probe "$G_BUSYBOX" wget -q -T 5 -O - http://web.g-s13.svc | grep -q web-ok; }

s13_prep() { g_ns 13 >/dev/null; }

s13_inject() {
  g_apply 13 >/dev/null <<YAML || return 1
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: g-s13}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      serviceAccountName: app
      automountServiceAccountToken: false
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
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: g-s13}
spec:
  selector: {app: Web}
  ports: [{port: 80, targetPort: 8080}]
YAML
  kubectl -n g-s13 rollout status deployment/web --timeout=120s >/dev/null || return 1
  g_wait 30 s13_no_endpoints
}

s13_symptom() {
  g_say "A probe Pod's request to the Service web in g-s13 fails, while the Pods look healthy."
  g_each <<'CMD'
kubectl -n g-s13 get pods
g_probe g-s13 probe "$G_BUSYBOX" wget -q -T 5 -O - http://web.g-s13.svc
kubectl -n g-s13 get endpointslice -l kubernetes.io/service-name=web
CMD
}

s13_check() {
  g_check 'the Service has at least 2 ready endpoints' g_wait 10 s13_ready_endpoints
  g_check 'a probe Pod gets the page from the Service' s13_probe_ok
  g_check_result
}

s13_reset() {
  kubectl -n g-s13 delete deployment,service -l 'gauntlet.example/scenario=13,!gauntlet.example/prep' --ignore-not-found --timeout=60s
  kubectl -n g-s13 wait --for=delete pod -l app=web --timeout=60s
  return 0
}
