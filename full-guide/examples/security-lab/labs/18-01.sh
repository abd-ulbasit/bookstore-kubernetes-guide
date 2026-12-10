#!/usr/bin/env bash
# Chapter 18.01: threat modelling as a method. Tier A, run with cluster=none.
#
# What it shows. A threat model written as code, then checked like code:
#   part 1  a model for a new "reviews" service written from a blank page with
#           pytm 1.4.1 (OWASP): the DFD element types, STRIDE per element,
#           the tool's findings ranked by likelihood x severity, and what
#           asserting a control does to them
#   part 2  an attack tree (AND/OR) for "read the payment credentials", solved
#           for the control that closes the most paths first
#   part 3  CVSS v4.0 base versus environmental scoring with the cvss library,
#           first against vectors and scores FIRST published
#   part 4  the Bookstore model as code (coarse: assets A1..A8 with a CIA tag,
#           trust boundaries TB1..TB10), diffed against THREAT-MODEL.md, and a
#           stale-model check that the reread triggers of 05.09 fire in a git
#           diff
#
# Tier A, but no cluster: this lab needs none, and the workflow input is
# cluster=none every run. It never calls kubectl, so there is no kind context
# to check and no p18-01-* namespace to create. It would be safe next to a
# real kubeconfig for that reason, and the chapter says it used no cluster.
#
# What it creates: a temporary directory with a Python virtual environment, the
# model files, and a throwaway git repository holding a copy of the Bookstore's
# THREAT-MODEL.md, raw-manifests and app files. The directory is removed on
# exit. Downloads: the pytm wheel from its GitHub release, verified against the
# SHA-256 the release publishes, and six more wheels from PyPI that pip
# installs in hash-checking mode. Nothing reaches a cloud account, and nothing
# is written in the repository.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
BOOKSTORE="$REPO/full-guide/examples/bookstore"
[ -f "$BOOKSTORE/THREAT-MODEL.md" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
trap 'cd /; rm -rf "$work"' EXIT

echo '## step 1: download the pytm release wheel and check it against the SHA-256 the release publishes'

run <<'CMD'
python3 --version
CMD
run <<'CMD'
curl -sSfL -O https://github.com/OWASP/pytm/releases/download/v1.4.1/pytm-1.4.1-py3-none-any.whl
CMD
run <<'CMD'
echo "6c9b17faa2959ec96071def048512d4d025bd4a7d1c02971d660b80455fa4708  pytm-1.4.1-py3-none-any.whl" | shasum -a 256 -c
CMD

# pip in hash-checking mode refuses any file whose hash is not listed. The
# pytm wheel is the file verified above. pydantic-core is the only package with
# a compiled wheel, so it lists the hashes of the CPython 3.11 to 3.14 wheels
# for Linux x86-64 and macOS arm64; pip takes the one that fits.
cat >requirements.txt <<'REQ'
pytm @ file:///pytm-1.4.1-py3-none-any.whl --hash=sha256:6c9b17faa2959ec96071def048512d4d025bd4a7d1c02971d660b80455fa4708
cvss==3.6 --hash=sha256:e342c6ad9c7eb69d2aebbbc2768a03cabd57eb947c806e145de5b936219833ea
pydantic==2.14.4 --hash=sha256:653a2ad9f6d8858529c77c72717d0ea991d6c6837fe683246b2f4b2bbfc3fadc
annotated-types==0.8.0 --hash=sha256:f072f4d804ea359e4eaf198b1af7a8b0943881a87f31bb764f8bf219bb9419e0
typing-extensions==4.16.0 --hash=sha256:481caa481374e813c1b176ada14e97f1f67a4539ce9cfeb3f350d78d6370c2e8
typing-inspection==0.4.5 --hash=sha256:bc210535442b39e1bf2805e0c7a17dfd6a4ace760c84c7f7d16245d23a6b1c39
pydantic-core==2.50.5 \
  --hash=sha256:488319076ec92908b91fc6265ce761f1d78748f69f85518564fd16bf333e1b70 \
  --hash=sha256:470bbc2495367f60d3ca849a8039e4c164701d10637e7743f4427d92651bdb6d \
  --hash=sha256:cbfde3ad127786f1dea1a6cd89a5eb824a16203f24743ad2b4e07506f43bc844 \
  --hash=sha256:88b543705849d0c59343f97c38296dbf59eb7b3c9565bd4fe1ed638ba38da5ed \
  --hash=sha256:40d5da89a632e6c6c938f93fdf54c534882d258a80f51ccfe1650cdedc12e82c \
  --hash=sha256:a9bcf23628860d5a90cacdc188ee3b7d0547a38eb985214f03e7002a6ca0e558 \
  --hash=sha256:639a51931869c0594d8723b2f529c547db1aa33dc9571d001dc205d896170c08 \
  --hash=sha256:e8fe516a4b3b06e4ff83b9adee4a786d28a617e5fb5fe90bda49fb6f52a5ac19
REQ
sed -i.bak "s#file:///#file://$work/#" requirements.txt && rm -f requirements.txt.bak

python3 -m venv venv || { echo "no virtual environment: lab cannot continue" >&2; exit 1; }
. venv/bin/activate

echo '## step 2: deliberate: the same check with a wrong digest, to show it can fail'
run <<'CMD'
echo "0000000000000000000000000000000000000000000000000000000000000000  pytm-1.4.1-py3-none-any.whl" | shasum -a 256 -c; echo "exit=$?"
CMD

echo '## step 3: install from the verified file and from PyPI, in hash-checking mode'
run <<'CMD'
python -m pip install --disable-pip-version-check -q --require-hashes --only-binary=:all: -r requirements.txt && echo "installed with --require-hashes"
CMD
run <<'CMD'
python -m pip list --disable-pip-version-check --format=freeze | grep -i -E '^(pytm|cvss|pydantic|pydantic[-_]core)=='
CMD

# ---------------------------------------------------------------------------
echo '## part 1: a model of a new service, written from a blank page'

# The model has three pieces, so a later step can add a block of controls
# before tm.process(). reviews_base.py is the DFD: boundaries, the five
# element types, the data and the flows.
cat >reviews_base.py <<'PY'
from pytm import (TM, Actor, Boundary, Classification, Data, Dataflow,
                  Datastore, DatastoreType, Server)

tm = TM("reviews")
tm.description = "Book reviews for the Bookstore"
tm.isOrdered = True

internet = Boundary("Internet")
ns_bookstore = Boundary("Namespace bookstore")
ns_data = Boundary("Namespace reviews-data")

reader = Actor("Reader")
reader.inBoundary = internet
moderator = Actor("Moderator")
moderator.inBoundary = internet

gateway = Server("Gateway")
gateway.inBoundary = ns_bookstore
api = Server("reviews-api")
api.inBoundary = ns_bookstore
orders = Server("orders")
orders.inBoundary = ns_bookstore
db = Datastore("reviews-db")
db.inBoundary = ns_data
db.type = DatastoreType.SQL

review = Data("Review text", classification=Classification.PUBLIC,
              isStored=True)
who = Data("Reviewer identity", classification=Classification.SENSITIVE,
           isPII=True, isStored=True)

f1 = Dataflow(reader, gateway, "Post or read a review")
f1.protocol, f1.dstPort, f1.data = "HTTPS", 443, review
f2 = Dataflow(gateway, api, "Route /api/reviews")
f2.protocol, f2.dstPort, f2.data = "HTTP", 8080, review
f3 = Dataflow(api, db, "Insert and select reviews")
f3.protocol, f3.dstPort, f3.data = "PostgreSQL", 5432, [review, who]
f4 = Dataflow(api, orders, "Did this reader buy the book?")
f4.protocol, f4.dstPort, f4.data = "HTTP", 8080, who
f5 = Dataflow(moderator, gateway, "Hide or restore a review")
f5.protocol, f5.dstPort, f5.data = "HTTPS", 443, review
PY

# The controls the service's code is asserted to have. Every one is a claim the
# model cannot check; the review of the code and the gates check it.
cat >reviews_controls.py <<'PY'
api.controls.validatesInput = True
api.controls.sanitizesInput = True
api.controls.encodesOutput = True
api.controls.authenticatesSource = True
api.controls.authorizesSource = True
api.controls.hasAccessControl = True
api.controls.handlesResourceConsumption = True
PY

printf 'tm.process()\n' >process.py
cat reviews_base.py process.py >reviews.py
cat reviews_base.py reviews_controls.py process.py >reviews_controlled.py

cat >dfd_report.py <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
kind = {"Actor": "external entity", "ExternalEntity": "external entity",
        "Server": "process", "Process": "process", "Datastore": "data store"}
count = {}
for e in m["elements"]:
    count.setdefault(kind.get(e["__class__"], e["__class__"]), []).append(e["name"])
count["data flow"] = [f["name"] for f in m["flows"]]
count["trust boundary"] = [b["name"] for b in m["boundaries"]]
for k in ("external entity", "process", "data store", "data flow", "trust boundary"):
    print(f"{k:16} {len(count[k])}  {'; '.join(count[k])}")
print(f"data classified: {len(m['data'])}")
PY

echo '## step 4: run the model: its elements, flows and boundaries are the DFD'
run <<'CMD'
python reviews.py --json reviews.json
CMD
run <<'CMD'
python dfd_report.py reviews.json
CMD

echo '## step 5: check what the JSON dump holds before building a diff on it: the model sets HTTPS and port 443 on the first flow'
run <<'CMD'
python -c "import json; f = json.load(open('reviews.json'))['flows'][0]; print({k: f[k] for k in ('name', 'protocol', 'dstPort')})"
CMD

echo '## step 6: the same model emits the diagram as Graphviz source, ready for dot'
run <<'CMD'
python reviews.py --dfd | grep -c 'subgraph cluster_boundary'
CMD
run <<'CMD'
python reviews.py --dfd | grep -c -e '->'
CMD

cat >stride_report.py <<'PY'
import json, sys
# STRIDE per element: which letters apply to which DFD element type. This is
# the chart from Larry Osterman's Microsoft blog post (see the chapter). A data
# store that holds logs also takes R; reviews-db holds none.
letters = {"external entity": "SR", "process": "STRIDE",
           "data store": "TID", "data flow": "TID"}
kind = {"Actor": "external entity", "ExternalEntity": "external entity",
        "Server": "process", "Process": "process", "Datastore": "data store"}
m = json.load(open(sys.argv[1]))
n = {}
for e in m["elements"]:
    n[kind[e["__class__"]]] = n.get(kind[e["__class__"]], 0) + 1
n["data flow"] = len(m["flows"])
total = 0
print(f"{'element type':16} {'count':>5}  {'letters':12} {'questions':>9}")
for k in ("external entity", "process", "data store", "data flow"):
    q = n.get(k, 0) * len(letters[k])
    total += q
    print(f"{k:16} {n.get(k, 0):>5}  {' '.join(letters[k]):12} {q:>9}")
print(f"STRIDE per element asks {total} questions of this diagram")
print(f"STRIDE per interaction visits {len(m['flows'])} (origin, destination, flow) interactions:")
for f in m["flows"]:
    print(f"  {f['source']} -> {f['sink']}: {f['name']}")
PY

echo '## step 7: STRIDE per element and per interaction, counted on this diagram'
run <<'CMD'
python stride_report.py reviews.json
CMD

cat >rank_findings.py <<'PY'
import json, sys
# The tool's findings carry a likelihood and a severity from its threat
# library. Likelihood x impact is their product; a finding with no likelihood
# is listed as unrated and not guessed.
like = {"Low": 1, "Medium": 2, "High": 3}
sev = {"Very Low": 1, "Low": 2, "Medium": 3, "High": 4, "Very High": 5}
m = json.load(open(sys.argv[1]))
top = int(sys.argv[2]) if len(sys.argv) > 2 else 8
rows, unrated = [], 0
for f in m["findings"]:
    if f["likelihood"] not in like:
        unrated += 1
        continue
    rows.append((like[f["likelihood"]] * sev[f["severity"]], f["target"], f["threat_id"], f["description"]))
rows.sort(key=lambda r: (-r[0], r[1], r[2]))
print(f"findings: {len(m['findings'])}, rated: {len(rows)}, unrated: {unrated}")
by = {}
for r in rows:
    by[r[0]] = by.get(r[0], 0) + 1
print("rated findings by score (likelihood 1..3 x severity 1..5): " +
      ", ".join(f"{s}: {by[s]}" for s in sorted(by, reverse=True)))
print(f"top {top}:")
for s, t, i, d in rows[:top]:
    print(f"  {s:>2}  {t:26} {i:6} {d[:50]}")
high = {}
for s, t, i, d in rows:
    if s >= 12:
        high[t] = high.get(t, 0) + 1
print("findings scoring 12 or more, by element:")
for t in sorted(high, key=lambda k: (-high[k], k)):
    print(f"  {high[t]:>2}  {t}")
PY

echo "## step 8: rank the findings by likelihood x severity; unrated ones are listed, not guessed"
run <<'CMD'
python rank_findings.py reviews.json
CMD

echo '## step 9: assert seven controls on reviews-api and run the model again'
cat >count_findings.py <<'PY'
import json, sys
for name in sys.argv[1:]:
    f = json.load(open(name))["findings"]
    api = [x for x in f if x["target"] == "reviews-api"]
    print(f"{name:26} findings: {len(f):3}, on reviews-api: {len(api):3}")
PY
run <<'CMD'
cat reviews_controls.py
CMD
run <<'CMD'
python reviews_controlled.py --json reviews_controlled.json
CMD
run <<'CMD'
python count_findings.py reviews.json reviews_controlled.json
CMD

# ---------------------------------------------------------------------------
echo '## part 2: an attack tree for "read the payment credentials"'

cat >attack_tree.py <<'PY'
from itertools import product

# A node is ("OR"|"AND", name, [children]) or a leaf ("LEAF", name, control).
# A leaf's control is the one that closes it, or None where the guide has no
# control that does. Only booleans: the tree carries no cost or probability.
TREE = ("OR", "read the payment provider credentials (A3)", [
    ("AND", "through the API server", [
        ("OR", "hold a credential that reaches the API", [
            ("LEAF", "L1 steal an operator kubeconfig", "short-lived credentials"),
            ("LEAF", "L2 read a mounted ServiceAccount token from a compromised Pod", "automountServiceAccountToken: false"),
        ]),
        ("LEAF", "L3 an RBAC rule lets the holder get that Secret", "one narrow Role per workload"),
    ]),
    ("AND", "inside the payments-worker Pod", [
        ("OR", "run code in the Pod", [
            ("LEAF", "L4 a compromised dependency in the image", None),
            ("LEAF", "L5 kubectl exec with a credential that may exec", "no pods/exec in any Role"),
        ]),
        ("LEAF", "L6 the Secret is mounted in the Pod", None),
    ]),
    ("AND", "from etcd", [
        ("OR", "reach etcd", [
            ("LEAF", "L7 root on a control-plane node", None),
            ("LEAF", "L8 the etcd client port takes a client with no certificate", "client certificates required"),
        ]),
        ("LEAF", "L9 Secrets are stored unencrypted at rest", "encryption at rest"),
    ]),
    ("AND", "from the node", [
        ("LEAF", "L10 escape the container to the node", "restricted Pod Security and a patched runtime"),
        ("LEAF", "L11 read the Pod's mounted Secret files on the node", None),
    ]),
    ("LEAF", "L12 read the value from a manifest in Git", "no Secret values in Git"),
])

def show(n, d=0):
    kind, name, rest = n
    tag = kind if kind != "LEAF" else ""
    ctl = f"   [closed by: {rest}]" if kind == "LEAF" and rest else ""
    print(f"{'  ' * d}{tag:3} {name}{ctl}")
    if kind != "LEAF":
        for c in rest:
            show(c, d + 1)

def paths(n, closed):
    """Minimal sets of leaves that reach this node, leaves under a closed control removed."""
    kind, name, rest = n
    if kind == "LEAF":
        return [] if rest in closed else [frozenset([name.split()[0]])]
    subs = [paths(c, closed) for c in rest]
    if kind == "OR":
        out = [p for s in subs for p in s]
    else:
        out = [frozenset().union(*combo) for combo in product(*subs)] if all(subs) else []
    return [p for p in set(out) if not any(q < p for q in set(out))]

def controls(n):
    kind, name, rest = n
    if kind == "LEAF":
        return [rest] if rest else []
    return [c for ch in rest for c in controls(ch)]

show(TREE)
every = sorted(set(controls(TREE)), key=controls(TREE).index)
open_paths = paths(TREE, set())
print(f"\npaths to the root with no control: {len(open_paths)}")
for p in sorted(open_paths, key=sorted):
    print("  " + " AND ".join(sorted(p, key=lambda x: int(x[1:]))))

closed, step = set(), 0
print("\nclose the control that removes the most remaining paths, one at a time:")
while True:
    now = len(paths(TREE, closed))
    best, gain = None, 0
    for c in every:
        if c in closed:
            continue
        g = now - len(paths(TREE, closed | {c}))
        if g > gain:
            best, gain = c, g
    if best is None:
        break
    closed.add(best); step += 1
    print(f"  {step}. {best}: closes {gain}, {now - gain} left")
spare = [c for c in every if c not in closed]
print("\ncontrols that close nothing more once those are in place (kept for depth): " + "; ".join(spare))
print("\nwhat is left once every control above is in place:")
for p in paths(TREE, closed):
    print("  " + " AND ".join(sorted(p, key=lambda x: int(x[1:]))))
PY

echo '## step 10: the tree, the paths it holds, and the order in which controls close them'
run <<'CMD'
python attack_tree.py
CMD

# ---------------------------------------------------------------------------
echo '## part 3: CVSS v4.0, base versus environmental'

cat >score_cvss.py <<'PY'
from cvss import CVSS4

def score(v):
    c = CVSS4(v)
    return c.base_score, c.severity

# Vectors and scores FIRST publishes at https://www.first.org/cvss/examples
# for CVE-2023-3089 (base, then base plus environmental) and CVE-2022-41741.
published = [
    ("CVE-2023-3089 base", "CVSS:4.0/AV:N/AC:L/AT:P/PR:N/UI:N/VC:H/VI:L/VA:L/SC:N/SI:N/SA:N", 8.3),
    ("CVE-2023-3089 base+environmental", "CVSS:4.0/AV:N/AC:L/AT:P/PR:N/UI:N/VC:H/VI:L/VA:L/SC:N/SI:N/SA:N/CR:H/IR:L/AR:L/MAV:N/MAC:H/MVC:H/MVI:L/MVA:L", 8.1),
    ("CVE-2022-41741 base", "CVSS:4.0/AV:L/AC:L/AT:P/PR:L/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N", 7.3),
]
print("cross-check against FIRST's published examples:")
for name, vec, want in published:
    got, sev = score(vec)
    print(f"  {name:34} library {got}  FIRST {want}  {'match' if got == want else 'MISMATCH'}")

# A made-up flaw in a database server that reviews-db runs: no CVE, an
# illustration. The base metrics describe the flaw and stay the same in every
# environment. The environmental metrics describe where it runs.
base = "CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:H/VI:H/VA:H/SC:N/SI:N/SA:N"
envs = [
    ("CVSS-B  base only", ""),
    ("CVSS-BE reviews-db: reachable only by reviews-api, PII, reviews not critical", "/MAV:A/CR:H/IR:H/AR:L"),
    ("CVSS-BE a lab database: no data, no one waits on it", "/MAV:A/CR:L/IR:L/AR:L"),
]
print("\none flaw, three scores:")
for name, extra in envs:
    got, sev = score(base + extra)
    print(f"  {got:>4} {sev:8} {name}")
PY

echo '## step 11: cross-check the library against FIRST, then score one flaw for two environments'
run <<'CMD'
python score_cvss.py
CMD

# ---------------------------------------------------------------------------
echo '## part 4: the Bookstore model as code, diffed against THREAT-MODEL.md'

# A throwaway repository, laid out like the Bookstore directory, with a model
# under threat-model/. The model is coarse: assets and the trust-boundary
# crossings of THREAT-MODEL.md. pytm has no CIA field, so each asset carries
# its tag in the Data description ("C:H I:H A:M"), on FIPS 199's three levels.
mkdir -p repo/threat-model
cp "$BOOKSTORE/THREAT-MODEL.md" repo/
cp -R "$BOOKSTORE/raw-manifests" "$BOOKSTORE/app" repo/

cat >repo/threat-model/bookstore.py <<'PY'
from pytm import (TM, Actor, Boundary, Classification, Data, Dataflow,
                  Datastore, Server)

tm = TM("bookstore")
tm.description = "Coarse model of the Bookstore: assets and trust boundaries"
tm.isOrdered = True

internet = Boundary("Internet")
workstations = Boundary("Workstations and CI")
suppliers = Boundary("Upstream suppliers")
cluster = Boundary("Cluster")

# Assets, with the CIA tag the 18.01 table gives: C, I, A on L, M or H.
Data("A1 Order and customer records", description="C:H I:H A:M",
     classification=Classification.SENSITIVE, isPII=True, isStored=True)
Data("A2 Database and broker credentials", description="C:H I:H A:M",
     classification=Classification.SECRET, isCredentials=True, isStored=True)
Data("A3 Credentials the payments worker uses to reach its provider",
     description="C:H I:H A:L", classification=Classification.SECRET,
     isCredentials=True, isStored=True)
Data("A4 Cluster credentials: kubeconfigs and ServiceAccount tokens",
     description="C:H I:H A:M", classification=Classification.SECRET,
     isCredentials=True)
Data("A5 Declared state: the manifests in Git", description="C:L I:H A:M",
     classification=Classification.PUBLIC, isStored=True)
Data("A6 Container images and their digests", description="C:L I:H A:M",
     classification=Classification.PUBLIC, isStored=True)
Data("A7 Storefront availability", description="C:L I:L A:H",
     classification=Classification.PUBLIC)
Data("A8 Audit records of API requests", description="C:M I:H A:M",
     classification=Classification.RESTRICTED, isStored=True)

r1 = Actor("R1 Anonymous internet client")
r1.inBoundary = internet
r2 = Actor("R2 Operator holding a kubeconfig")
r2.inBoundary = workstations
r3 = Actor("R3 CI pipeline")
r3.inBoundary = workstations
r6 = Actor("R6 Supplier of an upstream image or dependency")
r6.inBoundary = suppliers

gateway = Server("Gateway")
gateway.inBoundary = cluster
apps = Server("Bookstore workloads")
apps.inBoundary = cluster
other = Server("Workloads in another namespace")
other.inBoundary = cluster
api = Server("API server")
api.inBoundary = cluster
kubelet = Server("Kubelet")
kubelet.inBoundary = cluster
etcd = Datastore("etcd")
etcd.inBoundary = cluster
kernel = Server("Node kernel and runtime")
kernel.inBoundary = cluster
hub = Server("Argo CD hub")
hub.inBoundary = cluster

# One flow per trust boundary, named with its ID so a check can find it.
Dataflow(r1, gateway, "TB1 Internet to the Gateway")
Dataflow(gateway, apps, "TB2 Gateway to a Pod in the bookstore namespace")
Dataflow(apps, api, "TB3 Pod to the API server")
Dataflow(apps, kernel, "TB4 Container to the node kernel")
Dataflow(api, kubelet, "TB5 API server to the kubelet")
Dataflow(api, etcd, "TB6 API server to etcd")
Dataflow(r3, api, "TB7 CI and workstations to the cluster")
Dataflow(r6, kernel, "TB8 Registry to the node")
Dataflow(apps, other, "TB9 Namespace to namespace")
Dataflow(hub, api, "TB10 Argo CD on the hub to the API server of a member")
Dataflow(r2, api, "TB7 operator")

tm.process()
PY

cat >repo/threat-model/check_model.py <<'PY'
"""Fail when THREAT-MODEL.md and the pytm model disagree on assets or
trust boundaries, or when an asset has no CIA tag. Usage:
check_model.py THREAT-MODEL.md model.json"""
import json, re, sys

md = open(sys.argv[1]).read()
model = json.load(open(sys.argv[2]))

def section(title):
    m = re.search(r"^## " + re.escape(title) + r"\n(.*?)(?=^## |\Z)", md, re.S | re.M)
    return m.group(1) if m else ""

doc_assets = dict(re.findall(r"^\| (A\d+) \| (.+?) \|", section("Assets"), re.M))
doc_tbs = set(re.findall(r"^\| (TB\d+) \|", section("Trust boundaries"), re.M))
mod_assets, tags = {}, {}
for d in model["data"]:
    m = re.match(r"(A\d+) (.*)", d["name"])
    if m:
        mod_assets[m.group(1)] = m.group(2)
        tags[m.group(1)] = re.search(r"C:([LMH]) I:([LMH]) A:([LMH])", d.get("description") or "")
mod_tbs = {m.group(1) for f in model["flows"] if (m := re.match(r"(TB\d+) ", f["name"]))}

problems = []
for i in sorted(set(doc_assets) | set(mod_assets), key=lambda s: int(s[1:])):
    if i not in mod_assets:
        problems.append(f"{i} is in THREAT-MODEL.md and not in the model")
    elif i not in doc_assets:
        problems.append(f"{i} is in the model and not in THREAT-MODEL.md")
    elif doc_assets[i] != mod_assets[i]:
        problems.append(f"{i} is named differently: {doc_assets[i]!r} and {mod_assets[i]!r}")
    if i in mod_assets and not tags[i]:
        problems.append(f"{i} has no CIA tag")
for i in sorted(doc_tbs ^ mod_tbs, key=lambda s: int(s[2:])):
    where = "THREAT-MODEL.md" if i in doc_tbs else "the model"
    problems.append(f"{i} is only in {where}")
print(f"assets: {len(doc_assets)} in THREAT-MODEL.md, {len(mod_assets)} in the model, "
      f"{sum(1 for t in tags.values() if t)} with a CIA tag")
print(f"trust boundaries: {len(doc_tbs)} in THREAT-MODEL.md, {len(mod_tbs)} in the model")
for p in problems:
    print("DRIFT: " + p)
print("model and document agree" if not problems else f"{len(problems)} difference(s)")
sys.exit(1 if problems else 0)
PY

cd repo
echo '## step 12: the model and THREAT-MODEL.md agree on the assets, the CIA tags and the trust boundaries'
run <<'CMD'
python threat-model/bookstore.py --json ../bookstore.json
CMD
run <<'CMD'
python threat-model/check_model.py THREAT-MODEL.md ../bookstore.json; echo "exit=$?"
CMD

echo '## step 13: deliberate: add asset A9 and boundary TB11 to the document only, as a pull request that forgot the model would'
run <<'CMD'
awk '{print} /^\| A8 \|/ {print "| A9 | Review text and reviewer identity | Postgres in reviews-data |"} /^\| TB10 \|/ {print "| TB11 | Gateway to the reviews-api Pod | R1 |"}' THREAT-MODEL.md > ../THREAT-MODEL.drifted.md
CMD
run <<'CMD'
python threat-model/check_model.py ../THREAT-MODEL.drifted.md ../bookstore.json; echo "exit=$?"
CMD
cd ..

# ---------------------------------------------------------------------------
cat >repo/threat-model/stale_check.sh <<'SH'
#!/usr/bin/env bash
# Fail when a diff touches a file that a reread trigger of 05.09 names and the
# same diff leaves THREAT-MODEL.md and threat-model/ alone. Usage: BASE HEAD.
# Four of the six triggers are files. A new incident, or a finding the model
# did not name, leaves no file to match, so a person raises those.
changed=$(git diff --name-only "$1" "$2")
fired=0
trigger() {
  local hits; hits=$(printf '%s\n' "$changed" | grep -E "$2")
  if [ -n "$hits" ]; then fired=1; echo "trigger fired: $1"; printf '%s\n' "$hits" | sed 's/^/  /'; fi
}
trigger 'an entry point' '^raw-manifests/(40-services|50-ingress|51-gateway)'
trigger 'an identity' '^raw-manifests/05-serviceaccounts-rbac'
trigger 'a secret or a data store' '^raw-manifests/(12-redis|13-rabbitmq|16-db-credentials|20-postgres)'
trigger 'a base image or a dependency' '^app/[^/]+/(Dockerfile|go\.mod)'
if [ "$fired" = 0 ]; then echo "no trigger fired"; exit 0; fi
if printf '%s\n' "$changed" | grep -Eq '^(THREAT-MODEL\.md|threat-model/)'; then
  echo "the model changed in the same diff"; exit 0
fi
echo "STALE: a trigger fired and the model did not change"; exit 1
SH

echo '## part 4b: the stale-model check, fired by a git diff'
cd repo
git init -q -b main . && git add -A
git -c user.name=lab -c user.email=lab@example.invalid commit -q -m "base" && git tag base

# A pull request that adds the reviews service's identity and its Service and
# does not touch the model.
cat >>raw-manifests/05-serviceaccounts-rbac.yaml <<'YAML'
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: reviews-api-sa
  namespace: bookstore
automountServiceAccountToken: false
YAML
cat >>raw-manifests/40-services.yaml <<'YAML'
---
apiVersion: v1
kind: Service
metadata:
  name: reviews-api
  namespace: bookstore
spec:
  selector:
    app: reviews-api
  ports:
    - port: 8080
      targetPort: 8080
YAML
git add -A && git -c user.name=lab -c user.email=lab@example.invalid commit -q -m "add the reviews-api identity and Service" && git tag pr-no-model

echo '## step 14: a change that touches no trigger file passes'
git checkout -q -b docs base
echo "A note on the example." >> app/README.md
git add -A && git -c user.name=lab -c user.email=lab@example.invalid commit -q -m "docs only"
run <<'CMD'
bash threat-model/stale_check.sh base docs; echo "exit=$?"
CMD
git checkout -q main

echo '## step 15: deliberate: the identity and Service change, with the model left alone'
run <<'CMD'
bash threat-model/stale_check.sh base pr-no-model; echo "exit=$?"
CMD

echo '## step 16: the same change with the model reread and the review date moved'
git checkout -q -b with-model pr-no-model
sed -i.bak 's/^- \*\*Last reviewed:\*\* .*$/- **Last reviewed:** after the reviews-api identity was added./' THREAT-MODEL.md && rm -f THREAT-MODEL.md.bak
git add -A && git -c user.name=lab -c user.email=lab@example.invalid commit -q -m "reread the model"
run <<'CMD'
bash threat-model/stale_check.sh base with-model; echo "exit=$?"
CMD

# pytm's own staleness option compares file modification times with
# sourceFiles. A git checkout stamps every file with the checkout time, so
# on a fresh clone the comparison measures the order the files were written.
cat >stale_demo.py <<'PY'
from pytm import TM, Server
tm = TM("stale demo")
s = Server("identity")
s.sourceFiles = ["raw-manifests/05-serviceaccounts-rbac.yaml"]
tm.process()
PY
echo '## step 17: pytm --stale_days on a fresh clone of the repository that holds the changed file'
git clone -q --branch main "file://$PWD" ../fresh && cp stale_demo.py ../fresh/
cd ../fresh
run <<'CMD'
python stale_demo.py --stale_days 1; echo "exit=$?"
CMD
run <<'CMD'
python -c "import os; d = abs(os.stat('stale_demo.py').st_mtime - os.stat('raw-manifests/05-serviceaccounts-rbac.yaml').st_mtime); print('the two files were written', 'within 5 seconds of each other' if d < 5 else 'more than 5 seconds apart')"
CMD

echo '## cleanup: the temporary directory is removed on exit'
echo 'nothing was written outside it, and no cluster was used'
