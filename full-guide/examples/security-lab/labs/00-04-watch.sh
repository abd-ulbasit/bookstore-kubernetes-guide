#!/usr/bin/env bash
# Lab 00.04, watch steps: list, watch, bookmarks, chunked lists and 410 Gone,
# driven by hand against the API server.
#
# Run from the repository root, with KUBECONFIG pointing at a kind cluster
# you own or were given (the lab-on-runner.yml generic job and the local
# harness both do this with cluster=kind):
#   bash full-guide/examples/security-lab/labs/00-04-watch.sh
# Its output is appended to the chapter's transcript as steps 6b to 6i. The
# script refuses to run against any context that is not named kind-*, or if
# the namespace p00-04-watch already exists, and it never reaches a cloud.
#
# What it creates: the namespace p00-04-watch (Pod Security restricted, no
# Pods: the lab starts no workload), 12 to 13 ConfigMaps in it, and a
# kubectl proxy on a random 127.0.0.1 port. It runs etcdctl through
# kubectl exec in the etcd Pod to compact etcd once, which is what a cluster
# does by itself every five minutes. Everything is deleted on exit. Needs
# kubectl, curl, jq and, for the footprint at the end, docker on the same
# machine as the kind node. No tool is downloaded.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

case "$(kubectl config current-context 2>/dev/null)" in
  kind-*) ;;
  *) echo "refusing to run: the current context is not a kind cluster" >&2; exit 2 ;;
esac
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
for t in curl jq; do command -v "$t" >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

NS=p00-04-watch
# Never delete a namespace this script did not make: refuse if it exists.
if kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "refusing to run: namespace $NS already exists" >&2
  exit 2
fi
work=$(mktemp -d)
MADE_NS=
cleanup() {
  [ -n "$PROXY_PID" ] && kill "$PROXY_PID" 2>/dev/null
  [ -n "$MADE_NS" ] && kubectl delete namespace "$NS" --wait=true --ignore-not-found >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
export NS work

echo '## step 6b: the requests behind kubectl, and a proxy to read the API by hand'
run <<'CMD'
kubectl version --client | head -1; curl --version | head -1 | cut -d' ' -f1,2; jq --version
CMD
MADE_NS=1
run <<'CMD'
kubectl apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: p00-04-watch
  labels:
    pod-security.kubernetes.io/enforce: restricted
EOF
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do kubectl -n "$NS" create configmap "cm-$i" --from-literal=n="$i"; done
kubectl -n "$NS" label configmap cm-01 cm-02 cm-03 watched=yes
CMD
run <<'CMD'
kubectl -n "$NS" get configmaps -v=8 2>&1 | grep -E 'verb=|Accept:' | sed -E 's#^I[0-9]+ [0-9:.]+ +[0-9]+ round_trippers.go:[0-9]+\] ##; s#https://[^/]+#https://<apiserver>#; s# milliseconds=[0-9]+##'
CMD
run <<'CMD'
kubectl get --raw "/api/v1/namespaces/$NS/configmaps?limit=5" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}'
CMD
run <<'CMD'
kubectl proxy --port=0 > "$work/proxy.log" 2>&1 &
PROXY_PID=$!
sleep 3
cat "$work/proxy.log"
P="http://127.0.0.1:$(sed -n 's#.*127\.0\.0\.1:\([0-9]*\).*#\1#p' "$work/proxy.log")"
curl -sS "$P/api" | jq -c '{kind, versions}'
curl -sS "$P/apis" | jq -r '.groups | length | "API groups served: \(.)"'
CMD

echo '## step 6c: list semantics, and which store answers'
run <<'CMD'
counts() { printf 'ConfigMap lists served by: %s\n' "$(kubectl get --raw /metrics | grep -E '^apiserver_storage_list_total\{.*resource="configmaps"' | sed -E 's/.*storage="([^"]*)".* ([0-9]+)$/\1=\2/' | tr '\n' ' ' | sed 's/ *$//')"; }
BASE="$P/api/v1/namespaces/$NS/configmaps"
counts
echo "-- resourceVersion unset"; curl -sS "$BASE" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
echo "-- resourceVersion=0"; curl -sS "$BASE?resourceVersion=0" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
echo "-- limit=5, resourceVersion unset"; curl -sS "$BASE?limit=5" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
counts
CMD
run <<'CMD'
R0=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
kubectl -n "$NS" patch configmap cm-04 --type merge -p '{"data":{"n":"04b"}}'
R1=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "before the patch the list was at $R0, after it at $R1"
echo "-- NotOlderThan the old version"; curl -sS "$BASE?resourceVersion=$R0&resourceVersionMatch=NotOlderThan" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length)}'
echo "-- Exact at the old version"; curl -sS "$BASE?resourceVersion=$R0&resourceVersionMatch=Exact" | jq -c '{rv: .metadata.resourceVersion, n04: (.items[] | select(.metadata.name == "cm-04") | .data.n)}'
echo "-- Exact without a resourceVersion"; curl -sS "$BASE?resourceVersionMatch=Exact" | jq -c '{code, reason, message}'
export R0 R1
CMD

echo '## step 6d: a watch by hand'
run <<'CMD'
curl -sSN -D "$work/w.hdr" "$BASE?watch=true&resourceVersion=$R1&timeoutSeconds=6" > "$work/w.out" &
W=$!
sleep 1
kubectl -n "$NS" create configmap cm-13 --from-literal=n=13
kubectl -n "$NS" patch configmap cm-13 --type merge -p '{"data":{"n":"13b"}}'
kubectl -n "$NS" delete configmap cm-13
wait $W
grep -i -E '^HTTP|transfer-encoding|content-type' "$work/w.hdr"
jq -c '{type, name: .object.metadata.name, rv: .object.metadata.resourceVersion}' "$work/w.out"
CMD
run <<'CMD'
for q in "" "&resourceVersion=0" "&resourceVersion=$R1"; do
  echo "-- watch$q"
  curl -sSN "$BASE?watch=true$q&timeoutSeconds=2" | jq -r .type | sort | uniq -c | tr '\n' ' ' | sed 's/ *$//'; echo
done
CMD

echo '## step 6e: bookmarks'
run <<'CMD'
RS=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
curl -sSN "$BASE?watch=true&labelSelector=watched%3Dyes&allowWatchBookmarks=true&resourceVersion=$RS&timeoutSeconds=25" > "$work/b.out" &
W=$!
sleep 1
for i in 05 06 07 08 09 10 11 12; do kubectl -n "$NS" patch configmap "cm-$i" --type merge -p '{"data":{"n":"x"}}' >/dev/null; done
RN=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "the watch started at $RS and matches only watched=yes; eight other ConfigMaps changed; the list is now at $RN"
wait $W
jq -c '{type, rv: .object.metadata.resourceVersion, name: .object.metadata.name, keys: (.object | keys)}' "$work/b.out"
CMD

echo '## step 6f: a streaming list'
run <<'CMD'
curl -sSN "$BASE?watch=true&sendInitialEvents=true&allowWatchBookmarks=true&resourceVersionMatch=NotOlderThan&timeoutSeconds=3" > "$work/s.out"
jq -r .type "$work/s.out" | sort | uniq -c
jq -c 'select(.type == "BOOKMARK") | {type, rv: .object.metadata.resourceVersion, annotations: .object.metadata.annotations}' "$work/s.out"
CMD

echo '## step 6g: chunked lists and an expired continue token'
run <<'CMD'
curl -sSG "$BASE" --data-urlencode limit=5 > "$work/p1.json"
jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}' "$work/p1.json"
TOKEN=$(jq -r .metadata.continue "$work/p1.json")
echo "the token decodes to: $(printf '%s' "$TOKEN" | tr '_-' '/+' | base64 -d 2>/dev/null | tr -d '\000-\037')"
kubectl -n "$NS" patch configmap cm-02 --type merge -p '{"data":{"n":"02b"}}'
echo "-- page 2, after a write"
curl -sSG "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN" | jq -c '{rv: .metadata.resourceVersion, items: (.items|length), remaining: .metadata.remainingItemCount, has_continue: (.metadata.continue != null)}'
CMD
run <<'CMD'
kubectl -n "$NS" get configmaps --chunk-size=5 -v=6 2>&1 | grep '"Response"' | sed -E 's#^I[0-9]+ [0-9:.]+ +[0-9]+ round_trippers.go:[0-9]+\] ##; s#https://[^/]+#https://<apiserver>#; s#continue=[^&" ]*#continue=<token>#; s# milliseconds=[0-9]+##'
CMD
run <<'CMD'
ETCD=$(kubectl -n kube-system get pod -l component=etcd -o name)
ETCD_FLAGS="--endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
curl -sSG "$BASE" --data-urlencode limit=5 > "$work/p1.json"
TOKEN=$(jq -r .metadata.continue "$work/p1.json")
kubectl -n "$NS" patch configmap cm-03 --type merge -p '{"data":{"n":"03b"}}' >/dev/null
REV=$(kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS endpoint status --write-out=json | jq '.[0].Status.header.revision')
echo "etcd is at revision $REV"
kubectl -n kube-system exec "$ETCD" -- etcdctl $ETCD_FLAGS compact "$REV"
export ETCD ETCD_FLAGS TOKEN REV
CMD
run <<'CMD'
echo "-- right after the compaction: the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
jq -c '{kind, items: (.items | length), code, reason}' "$work/gone.json"
echo "-- right after the compaction: Exact at the first list's version"
curl -sSG -o "$work/e.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
jq -c '{kind, rv: .metadata.resourceVersion, items: (.items | length)}' "$work/e.json"
echo "-- right after the compaction: a watch from that version, and from version 1"
for v in "$R0" 1; do curl -sSN "$BASE?watch=true&resourceVersion=$v&timeoutSeconds=2" | jq -r .type | sort | uniq -c | tr '\n' ' ' | sed 's/ *$//'; echo; done
counts
CMD
run <<'CMD'
echo "-- 20 seconds after the compaction (the cache polls for compactions every 15 seconds)"
sleep 20
echo "-- the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
echo "-- Exact at the first list's version"
curl -sSG -o "$work/e.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
counts
CMD

echo '## step 6h: 410 Gone for a list, a continue token and a watch, and the relist that follows'
run <<'CMD'
echo "-- wait until the events recorded so far are older than 75 seconds, then write 120 times"
sleep 80
for i in $(seq 1 120); do curl -sS -o /dev/null -X PATCH -H 'Content-Type: application/merge-patch+json' -d "{\"data\":{\"n\":\"w$i\"}}" "$BASE/cm-12"; done
counts
CMD
run <<'CMD'
echo "-- the old continue token"
curl -sSG -o "$work/gone.json" -w 'HTTP %{http_code}\n' "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$TOKEN"
jq -c '{kind, code, reason, has_continue: (.metadata.continue != null)}' "$work/gone.json"
jq -r .message "$work/gone.json" | fold -s -w 90 | sed 's/ *$//'
echo "-- the token inside that 410 answer"
curl -sSG "$BASE" --data-urlencode limit=5 --data-urlencode "continue=$(jq -r .metadata.continue "$work/gone.json")" | jq -c '{rv: .metadata.resourceVersion, items: (.items | length), remaining: .metadata.remainingItemCount}'
echo "-- list at the version from before the compaction, Exact"
curl -sSG -w 'HTTP %{http_code}\n' -o "$work/e.json" "$BASE" --data-urlencode "resourceVersion=$R0" --data-urlencode resourceVersionMatch=Exact
jq -c '{code, reason, message}' "$work/e.json"
echo "-- watch from that version"
curl -sSN -o "$work/o.json" -w 'HTTP %{http_code}\n' "$BASE?watch=true&resourceVersion=$R0&timeoutSeconds=2"
jq -c 'if .kind == "Status" then {code, reason, message} elif .type == "ERROR" then {type, code: .object.code, reason: .object.reason, message: .object.message} else {type, name: .object.metadata.name} end' "$work/o.json"
echo "-- watch from version 1"
curl -sSN -o "$work/o.json" -w 'HTTP %{http_code}\n' "$BASE?watch=true&resourceVersion=1&timeoutSeconds=2"
jq -c 'if .kind == "Status" then {code, reason, message} elif .type == "ERROR" then {type, code: .object.code, reason: .object.reason, message: .object.message} else {type, name: .object.metadata.name} end' "$work/o.json" | head -3
CMD
run <<'CMD'
echo "-- relist, as an informer does after a 410"
RL=$(curl -sS "$BASE" | jq -r .metadata.resourceVersion)
echo "list: resourceVersion $RL"
curl -sSN "$BASE?watch=true&resourceVersion=$RL&timeoutSeconds=4" > "$work/r.out" &
W=$!
sleep 1
kubectl -n "$NS" patch configmap cm-01 --type merge -p '{"data":{"n":"01b"}}' >/dev/null
wait $W
jq -c '{type, name: .object.metadata.name, rv: .object.metadata.resourceVersion}' "$work/r.out"
counts
CMD

echo '## step 6i: the footprint of this lab'
run <<'CMD'
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
docker stats --no-stream --format 'node container: {{.MemUsage}} memory, {{.CPUPerc}} cpu' "$NODE"
cat /proc/pressure/memory 2>/dev/null || true
CMD
echo '## done'
