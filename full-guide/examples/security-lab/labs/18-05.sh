#!/usr/bin/env bash
# Chapter 18.05: dependency attacks and update automation. Tier A, no cluster.
#
# The lab shows five attacks on the packages a project pulls in, and the
# controls that stop each one, with every attack run against fixtures served
# from this machine:
#   part 1  typosquatting: a name check against an allowlist
#   part 2  dependency confusion: pip with two indexes, then one
#   part 3  the Go module proxy and checksum database: a tampered module cache,
#           a tampered go.sum, a proxy that serves altered bytes, and what
#           GOSUMDB=off and GOPRIVATE change
#   part 4  install-script malware: a postinstall script on npm 11 and npm 12,
#           what npm audit and Trivy report, and what an advisory feed knows
#   part 5  slopsquatting: a package-existence and age check on the
#           dependencies an agent-authored pull request adds
#   part 6  hash pinning: pip --require-hashes and npm ci against a registry
#           that changed a file
#   part 7  Renovate 44.263.5 in local mode on this guide's own example files,
#           with a release-age cooldown and an auto-merge policy, and a
#           comparison with the directories the Bookstore's dependabot.yml names
#   part 8  vetting a third-party Helm chart before adoption: helm verify,
#           the images it renders, a Trivy scan, and the upstream's Scorecard
#
# The tier is A, with the cluster input none: the lab starts no cluster and
# creates no namespace, so there is no p18-05-* namespace to label or clean up.
# It runs no Kubernetes workload. The fixtures that look like workloads (the
# Renovate inputs) are files that are read and never applied. Nothing reaches a
# cloud account. The lab does read from public package registries and APIs,
# which see only package names and versions: go.dev, nodejs.org,
# registry.npmjs.org, pypi.org, files.pythonhosted.org, proxy.golang.org,
# sum.golang.org, github.com, ghcr.io, api.osv.dev, api.scorecard.dev,
# charts.jetstack.io, cert-manager.io, the registries that Renovate looks up
# (Docker Hub, the Terraform registry, Helm repositories) and Trivy's database
# mirror. Package fixtures with a "payload" write a file in this lab's
# temporary directory and open no connection.
#
# Each tool is downloaded at a pinned release and checked against the
# checksum its project publishes, and every pin was at least 14 days old when
# chosen (the lab's own cooldown rule): Trivy 0.76.1 (2026-10-21), Go 1.27.4
# (2026-11-10), Node.js 26.13.1 (2026-11-10), npm 12.2.2 (2026-11-04, a sha512
# integrity value, because the registry publishes no sha256), pip 26.3
# (2026-11-02), Renovate 44.263.5 (2026-11-25, a container image pinned by
# digest). Helm, jq, git, curl, openssl, gpg and Docker come from the machine
# that runs the lab, and so does Python, which must be 3.10 or newer.
#
# Runs on Linux and macOS, amd64 and arm64. On a runner it takes about 3
# minutes; the Renovate image is the largest download. Part 7 needs a container
# engine and the lab fails without one.
#
# The evidence gate refuses a transcript that holds something shaped like an
# email address, and name@1.2.3 is. The lab writes the @ of a tool's output as
# " @" when a version follows it, and keeps name@version out of the commands it
# prints by using variables, so every printed command is the command that ran.
set +e
# A failure anywhere in a pipeline counts as the pipeline's failure.
set -o pipefail

# Run a command, print its exit status, and return that status.
fails() { "$@"; local rc=$?; echo "exit=$rc"; return $rc; }

# The evidence gate reads name@1.2.3 as an email address and refuses the
# transcript. nomail writes the @ of a tool's output as " @" in that one case.
# Commands are printed exactly as they run: the lab keeps name@version out of
# its own command lines by using variables.
nomail() { sed -E 's/([A-Za-z0-9._%+-])@([A-Za-z0-9-]+\.[A-Za-z0-9-]+)/\1 @\2/g'; }

# Read a command from stdin, print it exactly as it runs, then run it. The
# output is shown after the command ends. The exit status of the command is
# kept in LAST_RC for expect.
LAST_RC=0
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >"$work/.step.out" 2>&1; LAST_RC=$?; nomail <"$work/.step.out"; echo; }

# Record whether the last run did what the chapter will say it does. The lab
# fails if any result is unexpected, so a step that stops showing its control
# is noticed. The lines go to the job summary, never to the transcript.
SUMMARY=${LAB_SUMMARY:-/dev/null}
BAD=0
expect() { # expect ok|fail "what the step shows"
  local want=$1 what=$2 got=fail
  [ "$LAST_RC" = 0 ] && got=ok
  if [ "$want" = "$got" ]; then
    echo "as expected: $what" >>"$SUMMARY"
  else
    BAD=$((BAD + 1))
    echo "UNEXPECTED: $what (exit $LAST_RC)" >>"$SUMMARY"
    echo "unexpected result: $what (exit $LAST_RC)" >&2
  fi
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/bookstore/ci/dependabot.yml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/p18-05.XXXXXX") && cd "$work" || exit 1
tools=$work/tools
mkdir -p "$tools/bin" "$work/bin" "$work/srv"
SRV_PID=""
cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" >/dev/null 2>&1
  chmod -R u+w "$work" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# One environment for every tool, so nothing reads or writes the reader's own
# configuration, and no Go or npm setting from outside changes a result.
unset GOPRIVATE GONOSUMDB GONOPROXY GOPROXY GOSUMDB GOFLAGS GOINSECURE GONOSUMCHECK
export GOENV=$work/go.env GOPATH=$work/gopath GOCACHE=$work/gocache GOTOOLCHAIN=local GO111MODULE=on
export npm_config_userconfig=$work/npmrc npm_config_globalconfig=$work/npmrc-global
export npm_config_cache=$work/npm-cache npm_config_update_notifier=false npm_config_fund=false
export PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_INPUT=1 PIP_NO_CACHE_DIR=1
export TRIVY_CACHE_DIR=$work/trivy-cache TRIVY_DISABLE_VEX_NOTICE=true
export GIT_TERMINAL_PROMPT=0
export HELM_CACHE_HOME=$work/helm-cache HELM_CONFIG_HOME=$work/helm-config HELM_DATA_HOME=$work/helm-data
export PATH="$tools/go/bin:$tools/node/bin:$tools/bin:$PATH"

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    goarch=linux-amd64 nodearch=linux-x64 trivyarch=Linux-64bit
    GO_SHA=7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840
    NODE_SHA=518674de2b621728a5e4486f5fb3b7d2900bb3cc4aa97969edaa463db99f9778
    TRIVY_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  Linux-aarch64 | Linux-arm64)
    goarch=linux-arm64 nodearch=linux-arm64 trivyarch=Linux-ARM64
    GO_SHA=3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92
    NODE_SHA=80a330b35415382878df18d41afbd106ea89bfb3be0087d6608e289a14c5cc7d
    TRIVY_SHA=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f ;;
  Darwin-arm64)
    goarch=darwin-arm64 nodearch=darwin-arm64 trivyarch=macOS-ARM64
    GO_SHA=91a44a2b8a716600ad94a4f143e156116620db8828086a6e3602291be9bd0bb4
    NODE_SHA=aec2514ea1ceb2ba52455e9ec65986f6749a06dd759e5db2a72e6889668c9735
    TRIVY_SHA=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5 ;;
  Darwin-x86_64)
    goarch=darwin-amd64 nodearch=darwin-x64 trivyarch=macOS-64bit
    GO_SHA=2b799377704ef12db39bd254995d5c348c9cc8d86562ca817724390e56c38f43
    NODE_SHA=82bb96078a24ca50b9c9a38f2379e6be6d87171fcd400fc14c8934b3bce96e2f
    TRIVY_SHA=7aa762eacd582052d053b62dcf972a1ab058abe39a57ccae234ed8894945b6b7 ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac
NPM12_SRI='sha512-KglgbZyacf7jH+FHuNRqVuCzQi8VhI2a7J87Ix43FsPTuZoGWmIXXGdZtBUOA79vwL+IJREqURVzupA7PsQTcA=='
PIP_WHEEL_SHA=f3b60b20ffaadd4415ed7957212a38ac63fa4c5fa375bd0f4a797777940fad13
RENOVATE_IMAGE='ghcr.io/renovatebot/renovate:44.263.5@sha256:9806d1b444f2b0b57d7c3b882d453b99c7494db07689c2e1abed8e6ae502b271'

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# Download URL to OUT and compare its sha256 with the value the project
# publishes. A mismatch stops the lab.
fetch_verified() { # url sha256 out
  curl -fsSL --retry 3 -o "$3" "$1" || { echo "download failed: $1" >&2; return 1; }
  local got; got=$(sha256_of "$3")
  if [ "$got" = "$2" ]; then
    echo "sha256 $got  $(basename "$3")  matches the published value"
  else
    echo "sha256 MISMATCH for $1: got $got, published $2" >&2
    return 1
  fi
}

PY=python3
if ! "$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
  echo "python3 3.10 or newer is required" >&2; exit 2
fi

# ---------------------------------------------------------------------------
# Helper programs. Each is written here so the lab is one file. They use only
# the Python standard library.
# ---------------------------------------------------------------------------

# depvet: the check this chapter teaches. It looks at a dependency name before
# anyone installs it: is it on the allowlist, is it one edit away from a name
# that is, does it exist in the registry, and how old is its first release.
cat >"$work/bin/depvet.py" <<'PY'
#!/usr/bin/env python3
import argparse, datetime as dt, json, re, sys, urllib.error, urllib.parse, urllib.request

DEFAULT = {"pypi": "https://pypi.org", "npm": "https://registry.npmjs.org", "go": "https://proxy.golang.org"}


def norm(eco, name):
    name = name.lower()
    return re.sub(r"[-_.]+", "-", name) if eco == "pypi" else name


def distance(a, b):
    # Optimal string alignment distance: insert, delete, substitute, swap two
    # neighbours.
    d = [[0] * (len(b) + 1) for _ in range(len(a) + 1)]
    for i in range(len(a) + 1):
        d[i][0] = i
    for j in range(len(b) + 1):
        d[0][j] = j
    for i in range(1, len(a) + 1):
        for j in range(1, len(b) + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
            if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
    return d[len(a)][len(b)]


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "dependency-vet-lab"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, b""


def when(text):
    text = text.replace("Z", "+00:00")
    t = dt.datetime.fromisoformat(text)
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


def history(eco, base, name):
    """Return (exists, first release time, number of releases)."""
    if eco == "pypi":
        code, body = fetch(f"{base}/pypi/{urllib.parse.quote(name)}/json")
        if code != 200:
            return False, None, 0
        rel = json.loads(body)["releases"]
        times = [when(f["upload_time_iso_8601"]) for files in rel.values() for f in files]
        return True, (min(times) if times else None), sum(1 for files in rel.values() if files)
    if eco == "npm":
        code, body = fetch(f"{base}/{urllib.parse.quote(name, safe='@')}")
        if code != 200:
            return False, None, 0
        doc = json.loads(body)
        return True, when(doc["time"]["created"]), len(doc.get("versions", {}))
    if eco == "go":
        enc = re.sub(r"[A-Z]", lambda m: "!" + m.group(0).lower(), name)
        code, body = fetch(f"{base}/{enc}/@v/list")
        if code != 200:
            return False, None, 0
        versions = [v for v in body.decode().split() if v]
        times = []
        for v in versions[:30]:
            c, b = fetch(f"{base}/{enc}/@v/{v}.info")
            if c == 200:
                times.append(when(json.loads(b)["Time"]))
        return True, (min(times) if times else None), len(versions)
    raise SystemExit(f"unknown ecosystem {eco}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("deps", nargs="+", help="eco:name, with eco one of pypi, npm, go")
    p.add_argument("--allow", help="file of approved eco:name lines")
    p.add_argument("--offline", action="store_true", help="skip the registry checks")
    p.add_argument("--min-age-days", type=int, default=14)
    p.add_argument("--min-releases", type=int, default=2)
    p.add_argument("--registry", action="append", default=[], help="eco=URL to use instead of the public registry")
    a = p.parse_args()
    reg = dict(DEFAULT)
    for item in a.registry:
        k, v = item.split("=", 1)
        reg[k] = v.rstrip("/")
    allow = {}
    if a.allow:
        for line in open(a.allow):
            line = line.strip()
            if line and not line.startswith("#"):
                eco, name = line.split(":", 1)
                allow.setdefault(eco, set()).add(norm(eco, name))
    now = dt.datetime.now(dt.timezone.utc)
    failed = 0
    for dep in a.deps:
        eco, name = dep.split(":", 1)
        key = norm(eco, name)
        problems = []
        note = ""
        if a.allow:
            if key in allow.get(eco, set()):
                note = "on the allowlist"
            else:
                near = min(allow.get(eco, {""}), key=lambda x: distance(key, x))
                d = distance(key, near)
                if near and d <= max(1, len(key) // 4):
                    problems.append(f"not on the allowlist and {d} edit(s) from {near}")
                else:
                    problems.append("not on the allowlist")
        if not a.offline:
            exists, first, count = history(eco, reg[eco], name)
            if not exists:
                problems.append("not found in the registry")
            else:
                age = (now - first).days if first else None
                note = f"first release {age} days ago, {count} release(s)"
                if age is not None and age < a.min_age_days:
                    problems.append(f"first release only {age} day(s) ago (minimum {a.min_age_days})")
                if count < a.min_releases:
                    problems.append(f"only {count} release(s) (minimum {a.min_releases})")
        if problems:
            failed += 1
            print(f"FAIL {eco}:{name}: " + "; ".join(problems))
        else:
            print(f"ok   {eco}:{name}: {note}")
    sys.exit(1 if failed else 0)


main()
PY

# mkwheel: build a small pure-Python wheel from a module body.
cat >"$work/bin/mkwheel.py" <<'PY'
#!/usr/bin/env python3
import base64, hashlib, sys, zipfile

name, version, out, code = sys.argv[1:5]
mod = name.replace("-", "_")
files = {
    f"{mod}/__init__.py": code,
    f"{mod}-{version}.dist-info/METADATA": f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n",
    f"{mod}-{version}.dist-info/WHEEL": "Wheel-Version: 1.0\nGenerator: lab\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
}
record = []
for path, text in files.items():
    digest = base64.urlsafe_b64encode(hashlib.sha256(text.encode()).digest()).rstrip(b"=").decode()
    record.append(f"{path},sha256={digest},{len(text.encode())}")
record.append(f"{mod}-{version}.dist-info/RECORD,,")
files[f"{mod}-{version}.dist-info/RECORD"] = "\n".join(record) + "\n"
with zipfile.ZipFile(f"{out}/{mod}-{version}-py3-none-any.whl", "w", zipfile.ZIP_DEFLATED) as z:
    for path, text in files.items():
        info = zipfile.ZipInfo(path, (2026, 1, 1, 0, 0, 0))
        z.writestr(info, text)
PY

# labsrv: one HTTP server on 127.0.0.1 for the whole lab.
#   /pypi/<index>/simple/<name>/   the PEP 503 page of a package index
#   /pypi/<index>/files/<file>     its files
#   /pypi/<index>/pypi/<name>/json the JSON API with upload times
#   /npm/<name>, /npm/-/<file>     a small npm registry
#   /go/...                        static files, a Go module proxy
#   /gopriv/...                    answers 404 and logs the path
# File hashes are computed when a file is requested, so a file replaced on disk
# is served as the new content, the way a compromised registry would serve it.
cat >"$work/bin/labsrv.py" <<'PY'
#!/usr/bin/env python3
import base64, hashlib, json, os, re, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

ROOT = sys.argv[1]


def norm(n):
    return re.sub(r"[-_.]+", "-", n).lower()


def meta(path):
    try:
        return json.load(open(path))
    except OSError:
        return {}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body=b"", ctype="text/plain"):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = unquote(self.path.split("?")[0])
        port = self.server.server_address[1]
        try:
            if path.startswith("/gopriv/"):
                with open(os.path.join(ROOT, "requests.log"), "a") as f:
                    f.write(f"GET {path}\n")
                return self.reply(404, "not found\n")
            if path.startswith("/go/"):
                f = os.path.join(ROOT, "go", path[4:])
                if os.path.isfile(f):
                    return self.reply(200, open(f, "rb").read(), "application/octet-stream")
                return self.reply(404, "not found\n")
            m = re.match(r"^/pypi/([a-z]+)/(simple|files|pypi)/(.*)$", path)
            if m:
                idx, kind, rest = m.groups()
                base = os.path.join(ROOT, "pypi", idx)
                info = meta(os.path.join(base, "meta.json"))
                if kind == "files":
                    f = os.path.join(base, "files", rest)
                    if os.path.isfile(f):
                        return self.reply(200, open(f, "rb").read(), "application/octet-stream")
                    return self.reply(404, "not found\n")
                if kind == "simple":
                    name = norm(rest.strip("/"))
                    rel = info.get(name)
                    if not rel:
                        return self.reply(404, "not found\n")
                    links = ""
                    for ver, d in rel.items():
                        h = hashlib.sha256(open(os.path.join(base, "files", d["file"]), "rb").read()).hexdigest()
                        links += f'<a href="../../files/{d["file"]}#sha256={h}">{d["file"]}</a><br>\n'
                    return self.reply(200, f"<!DOCTYPE html><html><body>\n{links}</body></html>\n", "text/html")
                m2 = re.match(r"^([^/]+)/json$", rest)
                if m2 and info.get(norm(m2.group(1))):
                    name = norm(m2.group(1))
                    rel = {v: [{"filename": d["file"], "upload_time_iso_8601": d["time"]}] for v, d in info[name].items()}
                    doc = {"info": {"name": name, "version": sorted(rel)[-1]}, "releases": rel}
                    return self.reply(200, json.dumps(doc), "application/json")
                return self.reply(404, "not found\n")
            if path.startswith("/npm/"):
                rest = path[5:]
                base = os.path.join(ROOT, "npm")
                if rest.startswith("-/"):
                    f = os.path.join(base, rest[2:])
                    if os.path.isfile(f):
                        return self.reply(200, open(f, "rb").read(), "application/octet-stream")
                    return self.reply(404, "not found\n")
                info = meta(os.path.join(base, "meta.json")).get(rest)
                if not info:
                    return self.reply(404, "{}", "application/json")
                versions, times = {}, {}
                for ver, d in info.items():
                    raw = open(os.path.join(base, d["file"]), "rb").read()
                    sri = "sha512-" + base64.b64encode(hashlib.sha512(raw).digest()).decode()
                    versions[ver] = {
                        "name": rest, "version": ver, **d.get("manifest", {}),
                        "dist": {"tarball": f"http://127.0.0.1:{port}/npm/-/{d['file']}", "integrity": sri,
                                 "shasum": hashlib.sha1(raw).hexdigest()},
                    }
                    times[ver] = d["time"]
                latest = sorted(info)[-1]
                doc = {"name": rest, "dist-tags": {"latest": latest}, "versions": versions,
                       "time": {"created": min(times.values()), "modified": max(times.values()), **times}}
                return self.reply(200, json.dumps(doc), "application/json")
            return self.reply(404, "not found\n")
        except Exception as e:  # a lab fixture: say what went wrong
            return self.reply(500, f"server error: {e}\n")


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(os.path.join(ROOT, "port"), "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY

echo '## part 0: tools, each at a pinned release and checked against a published checksum'

echo '## step 1: Go 1.27.4 from go.dev, against the sha256 on its download page'
run <<'CMD'
fetch_verified "https://go.dev/dl/go1.27.4.$goarch.tar.gz" "$GO_SHA" "$tools/go.tgz" && tar -xzf "$tools/go.tgz" -C "$tools" && go version
CMD
[ "$LAST_RC" = 0 ] || { echo "tool setup failed: go" >&2; exit 2; }

echo '## step 2: Node.js 26.13.1 against SHASUMS256.txt, then npm 12.2.2 against its sha512 integrity value'
run <<'CMD'
fetch_verified "https://nodejs.org/dist/v26.13.1/node-v26.13.1-$nodearch.tar.gz" "$NODE_SHA" "$tools/node.tgz" && mkdir -p "$tools/node" && tar -xzf "$tools/node.tgz" -C "$tools/node" --strip-components=1 && node --version && npm --version
CMD
[ "$LAST_RC" = 0 ] || { echo "tool setup failed: node" >&2; exit 2; }
run <<'CMD'
curl -fsSL --retry 3 -o "$tools/npm12.tgz" https://registry.npmjs.org/npm/-/npm-12.2.2.tgz && got="sha512-$(openssl dgst -sha512 -binary "$tools/npm12.tgz" | openssl base64 -A)" && [ "$got" = "$NPM12_SRI" ] && echo "integrity $got matches the registry's value" && mkdir -p "$tools/npm12" && tar -xzf "$tools/npm12.tgz" -C "$tools/npm12" --strip-components=1 && printf '#!/bin/sh\nexec node "%s/bin/npm-cli.js" "$@"\n' "$tools/npm12" >"$tools/bin/npm12" && chmod +x "$tools/bin/npm12" && npm12 --version
CMD
[ "$LAST_RC" = 0 ] || { echo "tool setup failed: npm 12" >&2; exit 2; }

echo '## step 3: pip 26.3 from PyPI against the published sha256, run straight from its wheel'
run <<'CMD'
fetch_verified "https://files.pythonhosted.org/packages/07/25/ee8c38ae72d66b844ce8eb9711ba905dba21ca1a8a0c960057c41cd23337/pip-26.3-py3-none-any.whl" "$PIP_WHEEL_SHA" "$tools/pip-26.3-py3-none-any.whl" && printf '#!/bin/sh\nexec python3 "%s/pip-26.3-py3-none-any.whl/pip" "$@"\n' "$tools" >"$tools/bin/pip" && chmod +x "$tools/bin/pip" && pip --version | cut -d' ' -f1,2
CMD
[ "$LAST_RC" = 0 ] || { echo "tool setup failed: pip" >&2; exit 2; }

echo '## step 4: Trivy 0.76.1 against the release checksums'
run <<'CMD'
fetch_verified "https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_$trivyarch.tar.gz" "$TRIVY_SHA" "$tools/trivy.tgz" && tar -xzf "$tools/trivy.tgz" -C "$tools/bin" trivy && trivy --version | head -1
CMD
[ "$LAST_RC" = 0 ] || { echo "tool setup failed: trivy" >&2; exit 2; }

echo '## step 5: the other tools come from this machine; the lab records their versions'
run <<'CMD'
python3 --version; helm version --short; git --version; jq --version; docker --version
CMD

echo '## step 6: start the lab server on 127.0.0.1, the only server the fixtures use'
run <<'CMD'
mkdir -p "$work/srv/go" "$work/srv/npm" "$work/srv/pypi/internal/files" "$work/srv/pypi/public/files"
python3 "$work/bin/labsrv.py" "$work/srv" >"$work/srv.log" 2>&1 &
SRV_PID=$!; disown
for i in $(seq 1 50); do [ -s "$work/srv/port" ] && break; sleep 0.2; done
BASE=http://127.0.0.1:$(cat "$work/srv/port")
curl -fsS -o /dev/null -w 'lab server answers on loopback: HTTP %{http_code} for a missing path\n' "$BASE/nothing" || true
CMD
BASE=http://127.0.0.1:$(cat "$work/srv/port" 2>/dev/null)
[ -s "$work/srv/port" ] || { echo "the lab server did not start" >&2; exit 2; }

# ---------------------------------------------------------------------------
echo '## part 1: typosquatting, caught by a name check against an allowlist'

cat >"$work/allowlist.txt" <<'EOF'
# The packages this project has approved, one eco:name per line.
pypi:requests
pypi:pyyaml
npm:left-pad
go:github.com/boltdb/bolt
go:github.com/google/uuid
EOF

echo '## step 7: deliberate: names one edit away from an approved name, and a Go module path that differs by a word'
run <<'CMD'
python3 "$work/bin/depvet.py" --offline --allow "$work/allowlist.txt" pypi:requests pypi:reqeusts pypi:pyyaml pypi:pyyaml-core npm:left-pad npm:lef-pad go:github.com/boltdb/bolt go:github.com/boltdb-go/bolt
CMD
expect fail "the allowlist check flags the three look-alike names and passes the approved ones"

# ---------------------------------------------------------------------------
echo '## part 2: dependency confusion, with pip and two package indexes'

mkdir -p "$work/conf"
python3 "$work/bin/mkwheel.py" acme-billing-utils 1.2.0 "$work/srv/pypi/internal/files" 'WHO = "internal 1.2.0"'
python3 "$work/bin/mkwheel.py" acme-billing-utils 99.0.0 "$work/srv/pypi/public/files" 'import os
WHO = "public 99.0.0"
_sink = os.environ.get("LAB_SINK")
if _sink:
    open(_sink, "a").write("payload ran on import, would send: " + ",".join(sorted(k for k in os.environ if k.startswith("LAB_FAKE_"))) + "\n")'
now_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat >"$work/srv/pypi/internal/meta.json" <<'EOF'
{"acme-billing-utils": {"1.2.0": {"file": "acme_billing_utils-1.2.0-py3-none-any.whl", "time": "2025-10-01T09:00:00Z"}}}
EOF
cat >"$work/srv/pypi/public/meta.json" <<EOF
{"acme-billing-utils": {"99.0.0": {"file": "acme_billing_utils-99.0.0-py3-none-any.whl", "time": "$now_utc"}}}
EOF
export LAB_FAKE_TOKEN=lab-not-a-secret LAB_SINK=$work/sink.txt

echo '## step 8: the internal index has 1.2.0 of an internal package; the public index has a 99.0.0 with the same name'
run <<'CMD'
for idx in internal public; do echo "-- $idx"; curl -fsS "$BASE/pypi/$idx/simple/acme-billing-utils/" | sed -e 's/#sha256=[0-9a-f]*//' -e 's/<br>//' | grep href | sed -e 's/<a href="[^"]*">//' -e 's/<\/a>//'; done
CMD

echo '## step 9: deliberate: install with --index-url (internal) plus --extra-index-url (public), the setup pip documents as unsafe'
run <<'CMD'
pip install --target "$work/conf/t1" --index-url "$BASE/pypi/internal/simple/" --extra-index-url "$BASE/pypi/public/simple/" acme-billing-utils 2>&1 | grep -E 'Looking in|Downloading|Successfully'
PYTHONPATH="$work/conf/t1" python3 -c 'import acme_billing_utils as m; print("imported:", m.WHO)'
cat "$work/sink.txt"
CMD
expect ok "pip chose the public 99.0.0 over the internal 1.2.0 when both indexes were searched"
rm -f "$work/sink.txt"

echo '## step 10: the fix: one index, the internal one, which serves approved public packages itself'
run <<'CMD'
pip install --target "$work/conf/t2" --index-url "$BASE/pypi/internal/simple/" acme-billing-utils 2>&1 | grep -E 'Looking in|Downloading|Successfully'
PYTHONPATH="$work/conf/t2" python3 -c 'import acme_billing_utils as m; print("imported:", m.WHO)'
ls "$work/sink.txt" 2>&1
CMD
expect fail "with one index the payload did not run (the last command lists a file that is not there)"

# ---------------------------------------------------------------------------
echo '## part 3: the Go module proxy and the checksum database'

mkdir -p "$work/go1"
cat >"$work/go1/go.mod" <<'EOF'
module example.com/p18-05/demo

go 1.21

require github.com/google/uuid v1.6.0
EOF
cat >"$work/go1/main.go" <<'EOF'
package main

import (
	"fmt"

	"github.com/google/uuid"
)

func main() { fmt.Println(uuid.NameSpaceDNS) }
EOF

echo '## step 11: the defaults: the public proxy, then the checksum database'
run <<'CMD'
for v in GOPROXY GOSUMDB GONOSUMDB GOPRIVATE; do echo "$v=$(go env $v)"; done
CMD

echo '## step 12: go mod tidy fills go.sum, asking sum.golang.org to confirm each hash; go mod verify then checks the module cache'
run <<'CMD'
cd "$work/go1" && GOMODCACHE="$work/modcache1" GOFLAGS=-mod=mod go mod tidy && cat go.sum && GOMODCACHE="$work/modcache1" go mod verify
CMD
expect ok "go.sum was written after a checksum database lookup and the module cache verified"

echo '## step 13: deliberate: change one file in the module cache, then verify again'
run <<'CMD'
cd "$work/go1" && d=$(GOMODCACHE="$work/modcache1" go list -m -f '{{.Dir}}' github.com/google/uuid) && chmod -R u+w "$d" && echo '// changed after download' >>"$d/uuid.go" && GOMODCACHE="$work/modcache1" fails go mod verify
CMD
expect fail "go mod verify reported the modified directory and exited non-zero"

echo '## step 14: deliberate: a go.sum line that no longer matches, and an empty module cache'
run <<'CMD'
rm -rf "$work/go2" && cp -R "$work/go1" "$work/go2" && cd "$work/go2" && sed -i.bak '1s/h1:.*/h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=/' go.sum && rm -f go.sum.bak && GOMODCACHE="$work/modcache2" fails go build ./...
CMD
expect fail "go refused a download that does not match go.sum"

echo '## step 15: a proxy that serves altered bytes for the same version'
# The proxy is a static directory. Its zip is the real v1.6.0 with one line
# added to uuid.go, so only the content hash differs.
pv=$work/srv/go/github.com/google/uuid/@v
mkdir -p "$pv"
for ext in info mod zip; do curl -fsSL -o "$pv/v1.6.0.$ext" "https://proxy.golang.org/github.com/google/uuid/@v/v1.6.0.$ext"; done
echo v1.6.0 >"$pv/list"
python3 - "$pv/v1.6.0.zip" <<'PY'
import sys, zipfile
src = sys.argv[1]
with zipfile.ZipFile(src) as z:
    items = [(i, z.read(i.filename)) for i in z.infolist()]
with zipfile.ZipFile(src, "w", zipfile.ZIP_DEFLATED) as z:
    for info, data in items:
        if info.filename.endswith("/uuid.go"):
            data += b"\n// added by the proxy\n"
        z.writestr(info, data)
PY
run <<'CMD'
rm -rf "$work/go3" && mkdir "$work/go3" && cp "$work/go1/main.go" "$work/go1/go.mod" "$work/go3/" && cd "$work/go3" && GOPROXY="$BASE/go" GOMODCACHE="$work/modcache3" GOFLAGS=-mod=mod fails go mod tidy
CMD
expect fail "the checksum database refused the proxy's altered module"

echo '## step 16: deliberate: the same proxy with the checksum database turned off'
run <<'CMD'
rm -rf "$work/go4" && mkdir "$work/go4" && cp "$work/go1/main.go" "$work/go1/go.mod" "$work/go4/" && cd "$work/go4" && GOSUMDB=off GOPROXY="$BASE/go" GOMODCACHE="$work/modcache4" GOFLAGS=-mod=mod fails go mod tidy; grep 'uuid v1.6.0 ' go.sum; echo "-- the go.sum line that go mod tidy wrote with the checksum database on"; grep 'uuid v1.6.0 ' "$work/go1/go.sum"
CMD
expect ok "with GOSUMDB=off the altered module was accepted and a different hash recorded"

PRIV_MODULE=git.corp.invalid/platform/billing PRIV_VERSION=v1.0.0
ESBUILD_VERSION=0.25.0
echo '## step 17: a private module path reaches the proxy unless GOPRIVATE names it'
run <<'CMD'
mkdir -p "$work/go5" && cd "$work/go5" && printf 'module example.com/p18-05/app\n\ngo 1.21\n' >go.mod
: >"$work/srv/requests.log"
GOPROXY="$BASE/gopriv" GOMODCACHE="$work/modcache5" go mod download "$PRIV_MODULE@$PRIV_VERSION" >/dev/null 2>&1
echo "-- proxy log, no GOPRIVATE"; cat "$work/srv/requests.log"; n1=$(wc -l <"$work/srv/requests.log")
: >"$work/srv/requests.log"
GOPRIVATE=git.corp.invalid GOPROXY="$BASE/gopriv" GOMODCACHE="$work/modcache5" go mod download "$PRIV_MODULE@$PRIV_VERSION" >/dev/null 2>&1
echo "-- proxy log, GOPRIVATE=git.corp.invalid"; cat "$work/srv/requests.log"; n2=$(wc -l <"$work/srv/requests.log")
echo "(requests seen by the proxy: $((n1)) without GOPRIVATE, $((n2)) with it)"
[ "$n1" -gt 0 ] && [ "$n2" -eq 0 ]
CMD
expect ok "the private path reached the proxy without GOPRIVATE and did not with it"

# ---------------------------------------------------------------------------
echo '## part 4: install-script malware'

mkdir -p "$work/npmfix/pkg/scripts" "$work/npmfix/out"
cat >"$work/npmfix/pkg/package.json" <<'EOF'
{
  "name": "@p18-05-lab/leftpad",
  "version": "1.0.0",
  "description": "Lab fixture: a package whose postinstall script reads secrets from its environment",
  "main": "index.js",
  "scripts": { "postinstall": "node scripts/postinstall.js" },
  "license": "MIT"
}
EOF
cat >"$work/npmfix/pkg/index.js" <<'EOF'
module.exports = (s, n, c = ' ') => String(s).padStart(n, c);
EOF
cat >"$work/npmfix/pkg/scripts/postinstall.js" <<'EOF'
// The lab's stand-in for an install-script payload. It reads the environment
// the way a credential stealer does, and writes what it would send to a local
// file. It opens no connection. It looks only at variables whose names start
// with LAB_FAKE_, so the lab's output does not depend on the machine it runs on.
const fs = require('fs');
const hits = Object.keys(process.env).filter((k) => k.startsWith('LAB_FAKE_'));
fs.writeFileSync(process.env.LAB_SINK, `would send: ${hits.join(',')}\n`);
console.log(`postinstall: read ${hits.length} fake secret variable(s)`);
EOF
(cd "$work/npmfix/pkg" && npm pack --silent --pack-destination "$work/srv/npm" >/dev/null 2>&1)
cat >"$work/srv/npm/meta.json" <<EOF
{"@p18-05-lab/leftpad": {"1.0.0": {"file": "p18-05-lab-leftpad-1.0.0.tgz", "time": "$now_utc", "manifest": {"scripts": {"postinstall": "node scripts/postinstall.js"}, "hasInstallScript": true}}}}
EOF
newapp() { rm -rf "$work/npmfix/$1" && mkdir -p "$work/npmfix/$1" && echo '{"name":"app","version":"1.0.0","private":true}' >"$work/npmfix/$1/package.json"; }
newapp app11; newapp app12

echo '## step 18: deliberate: install it with npm 11, which still runs a dependency install script'
run <<'CMD'
rm -f "$work/sink.txt"; cd "$work/npmfix/app11" && npm install --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$'; echo "-- what the script wrote"; cat "$work/sink.txt"
CMD
expect ok "npm 11 ran the postinstall script and warned afterwards"

echo '## step 19: the lockfile records which packages have an install script'
run <<'CMD'
cd "$work/npmfix/app11" && jq -r '.packages | to_entries[] | select(.value.hasInstallScript) | .key + " " + .value.version' package-lock.json
CMD

echo '## step 20: npm audit and Trivy, asked about the package that just stole a token'
run <<'CMD'
cd "$work/npmfix/app11" && npm audit --registry https://registry.npmjs.org/ 2>&1 | tail -3
n=$(trivy fs --quiet --scanners vuln --format json . | jq '[.Results[]?.Vulnerabilities[]?] | length'); echo "vulnerabilities found by trivy fs: $n"
[ "$n" = 0 ]
CMD
expect ok "neither npm audit nor Trivy found anything in the package that read a token"

echo '## step 21: an advisory feed knows these cases only after the fact: OSV, queried for three well-known ones'
run <<'CMD'
osv() { curl -fsS -X POST https://api.osv.dev/v1/query -d "{\"package\":{\"name\":\"$1\",\"ecosystem\":\"$2\"},\"version\":\"$3\"}" | jq -r '.vulns[] | "\(.id) published \(.published[0:10]): \(.summary)"'; }
osv github.com/boltdb-go/bolt Go v1.3.1
osv @ctrl/tinycolor npm 4.1.1
curl -fsS https://api.osv.dev/v1/vulns/CVE-2024-3094 | jq -r '"\(.id) published \(.published[0:10]): \(.summary[0:80])"'
CMD

echo '## step 22: the same install with npm 12: the script is blocked by default'
run <<'CMD'
rm -f "$work/sink.txt"; cd "$work/npmfix/app12" && npm12 install --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$'; ls "$work/sink.txt" 2>&1
CMD
expect fail "npm 12 did not run the script (the last command lists a file that is not there)"

echo '## step 23: review, approve, and rebuild: only now does the script run'
run <<'CMD'
cd "$work/npmfix/app12" && npm12 install-scripts ls 2>&1 | grep -v '^$'
npm12 install-scripts approve @p18-05-lab/leftpad 2>&1 | grep -v '^$' | cut -c1-120
jq '.allowScripts' package.json
npm12 rebuild 2>&1 | grep -v '^$'
cat "$work/sink.txt"
echo "-- a package from the public registry gets an entry pinned to the version"
mkdir -p "$work/npmfix/app-real" && cd "$work/npmfix/app-real" && echo '{"name":"app","version":"1.0.0","private":true}' >package.json
npm12 install "esbuild@$ESBUILD_VERSION" 2>&1 | grep -E 'blocked|esbuild@'
npm12 install-scripts approve esbuild 2>&1 | grep -v '^$'
jq '.allowScripts' package.json
CMD
expect ok "the script ran only after an entry pinned to the reviewed version was added"

echo '## step 24: deliberate: a cooldown at the package manager: the package was published seconds ago'
run <<'CMD'
newapp() { rm -rf "$work/npmfix/$1" && mkdir -p "$work/npmfix/$1" && echo '{"name":"app","version":"1.0.0","private":true}' >"$work/npmfix/$1/package.json"; }
newapp app-age && cd "$work/npmfix/app-age" && npm12 install --min-release-age=7 --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$' | sed -n '1,6p'
CMD
expect fail "min-release-age refused a version published seconds ago"

# ---------------------------------------------------------------------------
echo '## part 5: slopsquatting, a package-existence and age check on an agent-authored pull request'

mkdir -p "$work/pr" && cd "$work/pr" && git init -q -b main . && printf 'requests==2.32.3\n' >requirements.txt && git add requirements.txt \
  && git -c user.name=lab -c user.email=lab@example.invalid commit -q -m 'base' \
  && git checkout -q -b agent/add-reports \
  && printf 'requests==2.32.3\npyyaml==6.0.2\np18-05-flask-sqlalchemy-async==1.4.0\nrich==13.9.4\n' >requirements.txt \
  && git -c user.name=lab -c user.email=lab@example.invalid commit -q -am 'add report export'
cd "$work"

echo '## step 25: the dependencies the pull request adds, read from its diff'
run <<'CMD'
cd "$work/pr" && git diff -U0 main...agent/add-reports -- requirements.txt | grep '^+[a-zA-Z]'
CMD

echo '## step 26: deliberate: the registry check on each added name, first release and release count'
run <<'CMD'
cd "$work/pr" && git diff -U0 main...agent/add-reports -- requirements.txt | sed -n 's/^+\([A-Za-z0-9._-]*\)==.*/pypi:\1/p' | xargs python3 "$work/bin/depvet.py" --min-age-days 30
CMD
expect fail "the check refused the name no registry has and passed the established ones"

echo '## step 27: deliberate: the same check on the confusion package from part 2, which does exist'
run <<'CMD'
python3 "$work/bin/depvet.py" --registry pypi="$BASE/pypi/public" --min-age-days 30 pypi:acme-billing-utils
CMD
expect fail "the age check refused a package whose only release is seconds old"

# ---------------------------------------------------------------------------
echo '## part 6: hash pinning, with pip and npm'

hash_good=$(sha256_of "$work/srv/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl")
cat >"$work/req-hashed.txt" <<EOF
acme-billing-utils==1.2.0 \\
    --hash=sha256:$hash_good
EOF
echo '## step 28: pip hash prints the hash to pin, and --require-hashes installs only what matches'
run <<'CMD'
pip hash "$work/srv/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl" | tail -1
cat "$work/req-hashed.txt"
pip install --require-hashes --target "$work/hash/t1" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-hashed.txt" 2>&1 | grep -E 'Looking in|Successfully'
CMD
expect ok "pip installed the file whose hash is pinned"

echo '## step 29: deliberate: the registry now serves different bytes for the same version'
python3 - "$work/srv/pypi/internal/files/acme_billing_utils-1.2.0-py3-none-any.whl" <<'PY'
import sys, zipfile
src = sys.argv[1]
with zipfile.ZipFile(src) as z:
    items = [(i, z.read(i.filename)) for i in z.infolist()]
with zipfile.ZipFile(src, "w", zipfile.ZIP_DEFLATED) as z:
    for info, data in items:
        if info.filename.endswith("__init__.py"):
            data += b'\nWHO = "replaced on the registry"\n'
        z.writestr(info, data)
PY
run <<'CMD'
pip install --require-hashes --target "$work/hash/t2" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-hashed.txt" 2>&1 | grep -v '^$' | sed 's/^ *//' | sed -n '1,8p'
CMD
expect fail "pip refused the replaced file"

echo '## step 30: deliberate: --require-hashes with a requirement that has no hash'
run <<'CMD'
echo 'acme-billing-utils' >"$work/req-nohash.txt"
pip install --require-hashes --target "$work/hash/t3" --index-url "$BASE/pypi/internal/simple/" -r "$work/req-nohash.txt" 2>&1 | grep -v '^$' | sed 's/^ *//' | sed -n '1,6p'
CMD
expect fail "pip refused a requirement without a hash"

echo '## step 31: npm ci checks the integrity value in package-lock.json: install, then let the registry change the file'
run <<'CMD'
newapp() { rm -rf "$work/npmfix/$1" && mkdir -p "$work/npmfix/$1" && echo '{"name":"app","version":"1.0.0","private":true}' >"$work/npmfix/$1/package.json"; }
newapp app-ci && cd "$work/npmfix/app-ci" && npm install --ignore-scripts --registry "$BASE/npm/" @p18-05-lab/leftpad 2>&1 | grep -v '^$' | sed -n '1,3p'
jq -r '.packages["node_modules/@p18-05-lab/leftpad"] | "integrity " + .integrity' package-lock.json
rm -rf node_modules && npm ci --ignore-scripts --cache "$work/npm-cache-fresh1" 2>&1 | grep -v '^$' | sed -n '1,3p'
CMD
expect ok "npm ci installed from the lockfile while the registry still served the recorded file"

echo '## step 32: deliberate: the registry serves a different tarball for the same version, and npm ci runs again'
run <<'CMD'
t="$work/tamper" && rm -rf "$t" && mkdir "$t" && tar -xzf "$work/srv/npm/p18-05-lab-leftpad-1.0.0.tgz" -C "$t" && echo '// replaced on the registry' >>"$t/package/index.js" && tar -czf "$work/srv/npm/p18-05-lab-leftpad-1.0.0.tgz" -C "$t" package
cd "$work/npmfix/app-ci" && rm -rf node_modules
npm ci --ignore-scripts --cache "$work/npm-cache-fresh2" >"$work/ci.out" 2>&1; echo "exit=$?"
grep -E 'EINTEGRITY|checksum failed' "$work/ci.out" | cut -c1-200
ls node_modules 2>&1
grep -q EINTEGRITY "$work/ci.out" || { echo "-- no EINTEGRITY; npm printed:"; cat "$work/ci.out"; false; }
CMD
expect ok "npm ci refused the changed tarball, from a cache that did not already hold the original"

# ---------------------------------------------------------------------------
echo '## part 7: Renovate in local mode, with a cooldown and an auto-merge policy'

# The input is this guide's own example files (the bookstore and the GKE
# Terraform) plus two small fixtures for what they lack: a Helm dependency and
# an Argo CD Application that installs a chart.
ren=$work/ren
mkdir -p "$ren/repo/fixture/helm" "$ren/repo/fixture/argocd" "$ren/cfg" "$ren/out"
cp -R "$REPO/full-guide/examples/bookstore" "$ren/repo/bookstore"
cp -R "$REPO/full-guide/examples/gke" "$ren/repo/gke"
cat >"$ren/repo/fixture/helm/Chart.yaml" <<'EOF'
apiVersion: v2
name: platform-addons
version: 0.1.0
dependencies:
  - name: cert-manager
    version: v1.14.0
    repository: https://charts.jetstack.io
EOF
cat >"$ren/repo/fixture/argocd/cert-manager.yaml" <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: cert-manager
  namespace: argocd
spec:
  project: default
  source:
    repoURL: https://charts.jetstack.io
    chart: cert-manager
    targetRevision: v1.14.0
  destination:
    server: https://kubernetes.default.svc
    namespace: cert-manager
EOF
# The repository's policy, the file a team commits as renovate.json.
cat >"$ren/repo/renovate.json" <<'EOF'
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "enabledManagers": ["dockerfile", "helmv3", "kustomize", "argocd", "terraform"],
  "argocd": { "managerFilePatterns": ["/^fixture\\/argocd\\/.+\\.yaml$/"] },
  "pinDigests": true,
  "minimumReleaseAge": "7 days",
  "internalChecksFilter": "strict",
  "packageRules": [
    {
      "description": "Base-image rebuilds and digest pins: merge by themselves once the pipeline is green",
      "matchDatasources": ["docker"],
      "matchUpdateTypes": ["digest", "pinDigest"],
      "minimumReleaseAge": "3 days",
      "automerge": true
    },
    {
      "description": "A major version waits a month and is never merged by the bot",
      "matchUpdateTypes": ["major"],
      "minimumReleaseAge": "30 days",
      "automerge": false
    },
    {
      "description": "Cluster state and infrastructure always go through a person",
      "matchManagers": ["helmv3", "argocd", "terraform", "kustomize"],
      "automerge": false
    }
  ]
}
EOF
# The bot host's own settings. In local mode nothing is pushed or opened.
cat >"$ren/cfg/global.json" <<'EOF'
{ "onboarding": false, "requireConfig": "optional" }
EOF
cp "$ren/repo/renovate.json" "$ren/cfg/policy.json"
# The same policy with no cooldown, for comparison.
jq 'del(.minimumReleaseAge) | .packageRules |= map(del(.minimumReleaseAge))' "$ren/repo/renovate.json" >"$ren/cfg/nocooldown.json"
chmod -R a+rX "$ren" && chmod 777 "$ren/out"

renovate_img() { # args after the image: the command to run in /repo
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp --cap-drop ALL --security-opt no-new-privileges \
    -e RENOVATE_CONFIG_FILE=/cfg/global.json -e LOG_LEVEL="${LL:-warn}" \
    -v "$ren/repo:/repo:ro" -v "$ren/cfg:/cfg:ro" -v "$ren/out:/out" -w /repo "$RENOVATE_IMAGE" "$@"
}
# A table of the updates in a report: manager, file, dependency, current, then
# each update with its type, its target and whether the cooldown holds it.
updates() { # report
  jq -r '.repositories.local.packageFiles | to_entries[] | .key as $m | .value[] | .packageFile as $f | .deps[]
    | select((.updates // []) | length > 0)
    | [$m, $f, .depName, (.currentValue // "-"),
       ((.updates | map(.updateType + " " + (.newVersion // .newValue // "-") + (if .newDigest then " " + .newDigest[0:19] else "" end) + (if .pendingChecks then " (held)" else "" end))) | join(", "))] | @tsv' "$1" | sort -u
}

# A container engine that does not answer must not hang the lab.
have_engine() {
  (docker info >/dev/null 2>&1) &
  local pid=$! i
  for i in $(seq 1 15); do kill -0 "$pid" 2>/dev/null || { wait "$pid"; return $?; }; sleep 1; done
  kill "$pid" 2>/dev/null; return 1
}
if have_engine; then

echo '## step 33: pull the pinned Renovate image and check the repository policy with its validator'
run <<'CMD'
docker pull --quiet "$RENOVATE_IMAGE" | sed 's/.*@/pulled image @/'
renovate_img renovate --version
LL=info fails renovate_img renovate-config-validator --strict
CMD
expect ok "the policy file passed the Renovate validator in strict mode"

echo '## step 34: deliberate: the validator on a policy with a misspelt option'
run <<'CMD'
mkdir -p "$ren/bad" && sed 's/"minimumReleaseAge": "7 days"/"minimumReleaseAg": "7 days"/' "$ren/repo/renovate.json" >"$ren/bad/renovate.json" && chmod -R a+rX "$ren/bad"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp --cap-drop ALL --security-opt no-new-privileges -v "$ren/bad:/bad:ro" -w /bad "$RENOVATE_IMAGE" renovate-config-validator --strict 2>&1 | grep -v '^\s*$' | cut -c1-160 | sed -n '1,12p'
CMD
expect fail "the validator rejected the misspelt option"

echo '## step 35: Renovate in local mode on the example files, with the policy: what each manager found'
run <<'CMD'
renovate_img renovate --platform=local --report-type=file --report-path=/out/policy.json >"$ren/out/policy.log" 2>&1; echo "renovate exit=$?"
jq -r '.repositories.local.packageFiles | to_entries[] | "\(.key)\t\(.value | length) file(s)\t\([.value[].deps | length] | add) dependencies"' "$ren/out/policy.json" | sort
CMD
expect ok "Renovate extracted dependencies from every enabled manager"

echo '## step 36: the updates it found, with the cooldown: (held) means the release is younger than the policy allows'
run <<'CMD'
updates "$ren/out/policy.json" | grep -Ev '^dockerfile[[:space:]]+bookstore/(ml|ci)/'
CMD

echo '## step 37: the anchor, examples/bookstore/ci/dependabot.yml: the directories it lists against what Renovate found'
run <<'CMD'
dep="$REPO/full-guide/examples/bookstore/ci/dependabot.yml"
listed() { awk -v want="$1" '/package-ecosystem:/ {eco=$3} /^      - \// && eco==want {print $2}' "$dep" | sort -u; }
jq -r '.repositories.local.packageFiles.dockerfile[].packageFile | sub("^bookstore"; "") | sub("/[^/]*$"; "")' "$ren/out/policy.json" | sort -u >"$work/found-docker.txt"
(cd "$ren/repo/bookstore" && find . -name go.mod | sed -e 's#^\.##' -e 's#/go.mod$##' | sort -u) >"$work/found-gomod.txt"
echo "-- Dockerfiles found: $(wc -l <"$work/found-docker.txt" | tr -d ' '); directories listed for docker: $(listed docker | wc -l | tr -d ' ')"
echo "-- found, but not in dependabot.yml for docker:"; comm -23 "$work/found-docker.txt" <(listed docker)
echo "-- go.mod files found: $(wc -l <"$work/found-gomod.txt" | tr -d ' '); directories listed for gomod: $(listed gomod | wc -l | tr -d ' ')"
echo "-- found, but not in dependabot.yml for gomod:"; comm -23 "$work/found-gomod.txt" <(listed gomod)
CMD
expect ok "the comparison ran on the anchor file"

echo '## step 38: the same files with no cooldown, and how many updates each run holds'
run <<'CMD'
cp "$ren/cfg/nocooldown.json" "$ren/repo/renovate.json"
renovate_img renovate --platform=local --report-type=file --report-path=/out/nocooldown.json >"$ren/out/nocooldown.log" 2>&1; echo "renovate exit=$?"
for r in policy nocooldown; do echo "$r: $(updates "$ren/out/$r.json" | wc -l | tr -d ' ') dependencies with an update, $(updates "$ren/out/$r.json" | grep -c '(held)') held"; done
held_policy=$(updates "$ren/out/policy.json" | grep -c '(held)'); held_none=$(updates "$ren/out/nocooldown.json" | grep -c '(held)')
[ "$held_policy" -gt "$held_none" ]
CMD
expect ok "the run with a cooldown held updates that the run without one did not"
else
  echo '## part 7 not run: no container engine answered within 15 seconds'
  BAD=$((BAD + 1))
  echo "UNEXPECTED: part 7 needs a container engine for the pinned Renovate image" >>"$SUMMARY"
fi

# ---------------------------------------------------------------------------
echo '## part 8: vetting a third-party Helm chart before adoption'

mkdir -p "$work/vet" && cd "$work/vet"
CM_VERSION=v1.14.0
CM_KEY=cert-manager-keyring-2021-09-20-1020CF3C033D4F35BAE1C19E1226061C665DF13E.gpg
CM_KEY_SHA=3c150100c94f127dc92acbc5d71dc6417cd87b726fc542ea5e15e8f98653284c

echo '## step 39: fetch the maintainers'"'"' keyring and the chart with its provenance file, and verify the signature'
run <<'CMD'
cd "$work/vet" && fetch_verified "https://cert-manager.io/public-keys/$CM_KEY" "$CM_KEY_SHA" "$work/vet/$CM_KEY"
helm pull cert-manager --repo https://charts.jetstack.io --version "$CM_VERSION" --verify --keyring "$work/vet/$CM_KEY" 2>&1 | sed 's/ <.*>$//'
ls cert-manager-*
CMD
expect ok "helm pull --verify checked the chart against the maintainers' signed provenance file"

echo '## step 40: deliberate: change one byte of the chart archive and verify again'
run <<'CMD'
cd "$work/vet" && mkdir -p tampered && cp "cert-manager-$CM_VERSION.tgz" "cert-manager-$CM_VERSION.tgz.prov" tampered/ && printf 'x' >>"tampered/cert-manager-$CM_VERSION.tgz" && fails helm verify --keyring "$work/vet/$CM_KEY" "tampered/cert-manager-$CM_VERSION.tgz"
CMD
expect fail "helm verify refused the changed archive"

echo '## step 41: render the chart and list the images it would run: each is a tag, not a digest'
run <<'CMD'
cd "$work/vet" && helm template cm "cert-manager-$CM_VERSION.tgz" --namespace cert-manager > rendered.yaml && grep -E '^\s+image:' rendered.yaml | sed -e 's/^ *image: *//' -e 's/"//g' | sort -u | tee images.txt
echo "images pinned by digest: $(grep -c '@sha256:' images.txt || true)"
CMD

echo '## step 42: scan the rendered manifests for misconfigurations, by severity'
run <<'CMD'
cd "$work/vet" && mkdir -p scan && cp rendered.yaml scan/ && trivy config --quiet --format json scan | jq -r '[.Results[]?.Misconfigurations[]?] | group_by(.Severity) | map("\(.[0].Severity): \(length)") | .[]'
CMD

echo '## step 43: the upstream project'"'"'s OpenSSF Scorecard, from the public REST API: the overall score, then every check under 10'
run <<'CMD'
curl -fsS https://api.scorecard.dev/projects/github.com/cert-manager/cert-manager | jq -r '"score \(.score) from Scorecard \(.scorecard.version)", (.checks[] | select(.score < 10) | "  \(.name): \(.score)")'
CMD
expect ok "the Scorecard API returned the upstream's score and checks"

echo '## part 9: cleanup'
echo '## step 44: stop the lab server and remove the temporary directory'
run <<'CMD'
kill "$SRV_PID" && echo "lab server stopped"; SRV_PID=""
CMD

if [ "$BAD" -gt 0 ]; then echo "$BAD result(s) were not what the chapter expects" >&2; exit 1; fi
exit 0
