#!/usr/bin/env bash
# Chapter 18.06: application security for platform engineers. Tier A (kind).
#
# Part 1 runs on the lab host. It builds a small Go service that is broken on
# purpose, reproduces five vulnerability classes against it (SQL injection,
# reflected XSS, path traversal, command injection, and an XML entity that Go
# refuses), scans it with Semgrep taint rules that the script writes and tests
# with `semgrep --test`, fixes each class, and scans again. It then shows the
# two policy pieces a SAST gate needs: a baseline run that fails on new
# findings only, and a suppression check that wants a reason and a date. It
# writes the findings as SARIF and reads the file back, and it runs Bandit on
# the guide's Python.
#
# Part 2 runs only against a kind cluster you own: the kubectl context must
# start with kind-. It creates the namespace p18-06-lab, labelled restricted,
# and runs three Deployments in it: the vulnerable service, a fixed build of
# it, and a stand-in that plays the cloud metadata endpoint and a partner API.
# The stand-in serves a credential that says it is fake. The script makes the
# service fetch the stand-in and the kube-apiserver for a caller, which is the
# SSRF chain, then closes it with a code fix and with a NetworkPolicy.
#
# Every tool is downloaded here at a pinned release and checked: the Go
# toolchain against the SHA-256 that go.dev publishes, Semgrep by the digest of
# its image, Bandit and its dependencies against SHA-256 hashes in a lock file.
# The service images are built from scratch, so no third-party image runs in
# the cluster. The script writes the vulnerable service only inside its own
# temporary directory and in p18-06-lab. It deletes everything it created.
# Nothing here reaches a cloud: the "metadata" address is a Service in the kind
# cluster, because kind has no metadata endpoint.
set +e

# Read a command from stdin, print it exactly as it runs, then run it. The
# output is kept in $LAST so a step can check it.
run() {
  local cmd; cmd=$(cat)
  printf '$ %s\n' "$cmd"
  eval "$cmd" >"$LASTF" 2>&1
  cat "$LASTF"
  echo
}

SUMMARY=${LAB_SUMMARY:-/dev/null}
summary() { printf '%s\n' "$*" >> "$SUMMARY"; printf 'summary: %s\n' "$*" >&2; }
fail=0
# expect LABEL REGEX: the last command's output must match REGEX.
expect() {
  if grep -Eq -- "$2" "$LASTF"; then summary "ok: $1"; else summary "FAILED: $1"; fail=1; fi
}
# expect_not LABEL REGEX: it must not match.
expect_not() {
  if grep -Eq -- "$2" "$LASTF"; then summary "FAILED: $1"; fail=1; else summary "ok: $1"; fi
}

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/bookstore/ci/semgrep/bookstore.yml" ] || { echo "not in the repository: $REPO" >&2; exit 2; }

for t in curl jq git docker python3 kubectl kind; do
  command -v "$t" >/dev/null 2>&1 || { echo "needs $t on the PATH" >&2; exit 2; }
done
ctx=$(kubectl config current-context 2>/dev/null)
case "$ctx" in
  kind-*) ;;
  *) echo "refused: kubectl context '$ctx' is not a kind cluster" >&2; exit 2 ;;
esac
CLUSTER=${ctx#kind-}
NS=p18-06-lab

work=$(mktemp -d) && cd "$work" || exit 1
# Docker would create a missing bind-mount source as root, so make it first.
mkdir -p app
LASTF="$work/last.out"
PIDS=""
cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null; done
  kubectl delete ns "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
  docker rmi -f p18-06-vuln:lab p18-06-fixed:lab p18-06-standin:lab >/dev/null 2>&1
  chmod -R u+w "$work" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# Git needs an identity to commit. It is set here, so no command shows it.
export GIT_AUTHOR_NAME=lab GIT_AUTHOR_EMAIL=lab@localhost GIT_COMMITTER_NAME=lab GIT_COMMITTER_EMAIL=lab@localhost
export GOFLAGS=-modcacherw GOTOOLCHAIN=local GOPATH="$work/gopath" GOCACHE="$work/gocache" GOTELEMETRY=off

# Pinned releases. The tag or version is in the comment, the check is in the value.
GO_VERSION=go1.27.5
SEMGREP_IMAGE=semgrep/semgrep@sha256:2408c330d17e5454690bb878ecbe48161ca20dca131c763128f0dc4b01e27d40 # 1.189.0
SQLITE_VERSION=v1.64.0   # modernc.org/sqlite, checked by go.sum against the Go checksum database

# semgrep runs from its pinned image, as the user who owns the files.
semgrep() {
  local rel=""
  case "$PWD" in "$work/app"*) rel=${PWD#"$work/app"} ;; esac
  docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e SEMGREP_SEND_METRICS=off \
    -v "$work/app:/src" -w "/src$rel" "$SEMGREP_IMAGE" semgrep "$@"
}
# findings: one line per finding, "file:line rule", from semgrep's JSON.
findings() { jq -r '.results[] | "\(.path):\(.start.line) \(.check_id)"'; }

echo '## part 1: the vulnerable service, on the lab host'
echo '## step 1: the tools, each at a pinned release and checked'

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)  gofile=$GO_VERSION.linux-amd64.tar.gz;  gosum=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91 ;;
  Linux-aarch64) gofile=$GO_VERSION.linux-arm64.tar.gz;  gosum=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb ;;
  Darwin-arm64)  gofile=$GO_VERSION.darwin-arm64.tar.gz; gosum=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0 ;;
  Darwin-x86_64) gofile=$GO_VERSION.darwin-amd64.tar.gz; gosum=830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597 ;;
  *) echo "no Go release pinned for $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
run <<'CMD'
curl -fsSL -o "$gofile" "https://go.dev/dl/$gofile"
echo "$gosum  $gofile (published by go.dev)"
echo "$(sha256_of "$gofile")  $gofile (downloaded)"
[ "$(sha256_of "$gofile")" = "$gosum" ] && echo "checksum matches" || echo "CHECKSUM MISMATCH"
CMD
expect 'the Go toolchain matches its published SHA-256' '^checksum matches$'
[ "$(sha256_of "$gofile")" = "$gosum" ] || { echo "stopping: the Go download does not match its checksum" >&2; exit 3; }
mkdir goroot && tar -xzf "$gofile" -C goroot --strip-components=1 && rm "$gofile"
export GOROOT="$work/goroot" PATH="$work/goroot/bin:$PATH"

run <<'CMD'
go version
CMD

run <<'CMD'
echo "$SEMGREP_IMAGE" && docker pull -q "$SEMGREP_IMAGE" >/dev/null && semgrep --version
CMD
expect 'Semgrep runs from the pinned image' '^1\.189\.0$'

cat >req.lock <<'LOCK'
# This file was autogenerated by uv via the following command:
#    uv pip compile req.in --generate-hashes --python-version 3.12 -o req.lock --universal
bandit==1.9.4 \
    --hash=sha256:b589e5de2afe70bd4d53fa0c1da6199f4085af666fde00e8a034f152a52cd628 \
    --hash=sha256:f89ffa663767f5a0585ea075f01020207e966a9c0f2b9ef56a57c7963a3f6f8e
    # via -r req.in
colorama==0.4.6 ; sys_platform == 'win32' \
    --hash=sha256:08695f5cb7ed6e0531a20572697297273c47b8cae5a63ffc6d6ed5c201be6e44 \
    --hash=sha256:4f1d9991f5acc0ca119f9d443620b77f9d6b33703e51011c16baf57afb285fc6
    # via bandit
markdown-it-py==4.3.0 \
    --hash=sha256:7aa1511a46c39138de78d9eba92ce47e63124d8003fc98b3a351909e04239efa \
    --hash=sha256:91a58fa5b72c71a40cf7177250fd767480d7a2bb3ac426ccfb76fb90305fdaaa
    # via rich
mdurl==0.1.2 \
    --hash=sha256:84008a41e51615a49fc9966191ff91509e3c40b939176e643fd50a5c2196b8f8 \
    --hash=sha256:bb413d29f5eea38f31dd4754dd7377d4465116fb207585f97bf925588687c1ba
    # via markdown-it-py
pygments==2.21.0 \
    --hash=sha256:2363c69b61c4a97c838da3b130dcd6468f4848992b21a82f2a63ec34377137d9 \
    --hash=sha256:610ca751c9bc2492b38eb9a38a7fbc93edbbb2d7182edaf34e66ae493dee5c8c
    # via rich
pyyaml==6.0.4 \
    --hash=sha256:070c22b6f490d6cc30912be9fb9ab1af9c752769b39b53616f6510c3f038ee6a \
    --hash=sha256:0a3a351f04dc124f9357512bdb80ac37cd1750cf1371da33e7cbb96d80ac865f \
    --hash=sha256:0db75f402e99c25239003a499c214a61947b4ef5312af34711d4c63e5c179318 \
    --hash=sha256:1088ad740f50c13178dad16fbc2fa1f634c791d42c7009fdb390e38e5b90b788 \
    --hash=sha256:12a155bc41509d71a2eb73e2191d9e400c1345ea99ac3d9946c31f40a4c840f8 \
    --hash=sha256:131d11bd9b60d705a6388366d77ed67850995a4d2be85fe149785a257c17e531 \
    --hash=sha256:132c3c7c37a8e6f334921b05cfea5d26e241d792dcbb4db0462129d25ca53b43 \
    --hash=sha256:15c52bb238a15bb4fd7e6342a5ac71d594507667c7fe0e5a5abbc0f6875d1e91 \
    --hash=sha256:1631d566655f3af7d6c4a4485267830f6b680d3dc9704b659b3c3f4541b5a3fe \
    --hash=sha256:180ac792c958c2173f6e4467c55ae5f73ab1a9a624ee29fc7095c56d5e3a4055 \
    --hash=sha256:18ea9bda247857fc0de05181675dc116b54c1b04ca3db71de5d2108c882823b7 \
    --hash=sha256:1d2f08c122727c86f8303bb1dd45159ca1de1f2d68798e671ec46974e321008e \
    --hash=sha256:1db4d51d3c2c9545dd44c614febc4594240754f74b30d8e501415b118347f0d1 \
    --hash=sha256:2018fda285d1289527a389e1b4ace1e2d3af410930f949136b55ecb0747744d1 \
    --hash=sha256:2c11be5ab4d9f603a598b5ce93a2064ae38087bdf1b384c5397170054cda4e36 \
    --hash=sha256:33506a2620f0e7c49858f09cb44e99f144878d03af3d9c10aa136e9a1d103bcd \
    --hash=sha256:34edca7ab64b705ee7c80bf3f9ac609240677db11e83d9317191f483a4b5a433 \
    --hash=sha256:3c7129bcee5c88c1450802cc6a95b690ee7c51bfcc7a9b60bbd9549a7a4fcbe6 \
    --hash=sha256:41b4669c3a8fd5750e594dff59d3e62d40e321fec467b50449603710ed0a68f3 \
    --hash=sha256:45e37dd647db9d67b757444c74060c064ace5fdaa08f42bf4fda3812275d423e \
    --hash=sha256:49e38a95e24738908ea852e61df0abc58d1e4d4f974ccdb2386eaee412bedc67 \
    --hash=sha256:4a2a8f27d24d4cdc05aa11df5f4c08e13f30d9e6674809b6a5ddcfcba49a653a \
    --hash=sha256:4a329472db6c8858ebd94f2214a54c8bff8f035a6cc7af1ab39cc1b33a5f0e56 \
    --hash=sha256:4d1e8d6e345b4b4424a05a11e699e999e65a88f422f73636f8a0b354bf219ffa \
    --hash=sha256:4d30c2f186612bd2f9f07c08a4c96721af59cfc8da3ec7cb27dfa2834e8bb019 \
    --hash=sha256:4d3bbc5e8a84a5a6775adecac786f489510a7159b1c343d6f31426d888cfdd6e \
    --hash=sha256:50588147ab2c6a59b5f990a4905db80899a6c2bd197e046a6201f1e67587e794 \
    --hash=sha256:52460c6dd874b22d49fda228fac59da74d7a7b06175ffcc80bfa3ba5389d7f73 \
    --hash=sha256:5246a0feaaac497b09c9462aa926280ae02fc8791b0099c0a925ebd7c7f249a6 \
    --hash=sha256:54c23934cf166bb2090d73d82b1388aadb1cead5e73885223dcfa4a459a22d43 \
    --hash=sha256:573debb9fe3075423d4f823795a678580e597218c25baef178d532b124a25a25 \
    --hash=sha256:609e8efaffa5662da16b7d53eef76fc4eedbbe56fce5829b67ba808a6e35d399 \
    --hash=sha256:60e9da2772e259307650e03c24f50e3bc2d9fa5ed1ba44c47582e13b0e7708d1 \
    --hash=sha256:61eef2f08e977b725f37a8d1663f5a222c6f09207ac0794030d5fca062e7c96e \
    --hash=sha256:622aa875fa6533f25fedcffe23079357d65a690d462200afed5d8e9d0e01ebee \
    --hash=sha256:62c5b5669b05dabf991a705f3a3601f57b65e95121a1d3e3a4ae4446c8632865 \
    --hash=sha256:67da066ca12eb60114ea87f2ecbcca622fff0c205c743cc900437127564fabf6 \
    --hash=sha256:69380d4bae12aab2a2c9532deff6a2841bc9fda47c333691bd2368b696301768 \
    --hash=sha256:6ac167ebebc0c387290406a337b9b5c8c343fa5f7928d5941e45a94b8ba3aa39 \
    --hash=sha256:71bb5b87465d88d1dfc577115af6d435bff9b26f2512936f610c26aa55966028 \
    --hash=sha256:730788375056c43d3ac15bd894c9cd2fb7a931a38b302f408620c64b3ef176ed \
    --hash=sha256:7335809813ec838d9cd334b1744cda33deb141c9ef23a9c0df371c37980d3851 \
    --hash=sha256:78be5a1b05a5d1fd46d0290393e5deeb581fa617585462c1b84f7c6b0cb1e489 \
    --hash=sha256:84e97378010f3da8daf673b82d39ed638098d236a1b760d61c0c1348a642bd70 \
    --hash=sha256:8708f6ab9c2581ffa05f66dae3206bb0385949650537d7295fc7ab0d6454dd70 \
    --hash=sha256:872d2a592289061c1b987e335b3568a2616b474be02bd0608d8f551a385441cd \
    --hash=sha256:88a089e6424a8a256321270620d5a4328ad5227fb2061b07d33f596894336914 \
    --hash=sha256:8e0cd755ce5e9009fd95f9c553e5942478feb8f7dffa19435641fcdc3c20e8ca \
    --hash=sha256:914b19e17814315fbcca52031bf79b68237f3d87a948c584a667b18b468e4df7 \
    --hash=sha256:93bfb2459195406a518e2f487a9bbf01df240175f31e06f5a252ac6734c7bbf0 \
    --hash=sha256:93da48af92c84c4236578e330a514ca324362c0bb62894d8d2343363ed57ff03 \
    --hash=sha256:9d4211f080920629a90c9e31c51e326fb70cfae38f18d4128b9913c23642bace \
    --hash=sha256:9e7ec9dc75cadd392fd687cc9b8ccf7dd59ada0a991e0d14ae0fad9ecdba00c3 \
    --hash=sha256:a266cf55ee5cf63c1803432a61c6386e750e0012ca49d12d26ccb0ffd80b343a \
    --hash=sha256:a3cc63af3d639d1609143711837b926183418260aae89ed95193c07b25b99d33 \
    --hash=sha256:a56491babf0d976625807953bd192dd9de973fccb3270e77b1a795b152a26175 \
    --hash=sha256:a65339c24f2fb8d4419e06ceec1bda98bdcff727b3b533a81d5af6bb2dd34520 \
    --hash=sha256:ab874ebcc5c12c31c859a9e9fe159d688df1f7a099818ef8a35906264a8f5d6b \
    --hash=sha256:b525488d5addf5d59ff4610cd8b1deab9dc97fe0fb3fb74533d7f65e9792bd92 \
    --hash=sha256:b9fe0b8c65a1611053eb7fcaa7c022f655b7eebeb0ea034572615453cae6b843 \
    --hash=sha256:c0d68d972f6f6417b4e85e9522f3d57bb4fbc924379766ccd87254a31009c1cd \
    --hash=sha256:c24097c0462f66358c99dc83d3e1850e005f6293cfa1df1edb243428da1668bf \
    --hash=sha256:c57e40928738c4a202852759f9e1ee2c7063429a9469ee1ac15651bbf7d69963 \
    --hash=sha256:c604dc2613c417130479cdd6e55c2faa691b6365aa82b3dafddfcecc2eaf1ac7 \
    --hash=sha256:c680622f85979f2ff59b4ae44c1ecb5566b2f0f0ffe5d0dc8b4bb6a0e916dabb \
    --hash=sha256:d276f23e2371deb5ee68dd252cc9c2402b806b54d8d2cc7efbb6c34c3a78d886 \
    --hash=sha256:d58fe9fa2056fed24f055b74d5dc808fa1f5d084c22e4118f0a08253fe677ffd \
    --hash=sha256:e24bf71af8a432d7808fabff134d38dfe16d3cbb41f2873bb4b1e42422de0a1a \
    --hash=sha256:e39017e1cef43d03b2ba427f60213e4b36dbc6fb092235fa3de3a510ce064d3c \
    --hash=sha256:e956541cc7a3fff2bb5b17aeb6c5bb42c86c8e6dafb5ebdd41a05e72e702076b \
    --hash=sha256:ed9b957abb12f6ffcd92d5db32fa3ffd4e4a8423d80ddd51b4efa63b42f6a76b \
    --hash=sha256:efe68ed09903cca9ab4117c2b9ea6ee8d369818808945bb5a7fa8009b5630b45 \
    --hash=sha256:f1a4a85b419f5cb6470dd4be5f766bc59532f11b9c22c076b58a0348f05dca5f \
    --hash=sha256:f5c410f9e2ffc9286279a46f2e8c107edaf3b1123510af59c828a9c15b23c9db \
    --hash=sha256:f617e4e5c619fef5284335b24e3af3a77ce08dc5c389ff4b25033bb2749032b7
    # via bandit
rich==15.0.0 \
    --hash=sha256:33bd4ef74232fb73fe9279a257718407f169c09b78a87ad3d296f548e27de0bb \
    --hash=sha256:edd07a4824c6b40189fb7ac9bc4c52536e9780fbbfbddf6f1e2502c31b068c36
    # via bandit
stevedore==5.10.0 \
    --hash=sha256:47c48dc09e75933106c1bba0a7690eef3b5acecdb807df6d47cc40b2532fa927 \
    --hash=sha256:6005f32c09dc3159802a61c04862770e439e32db22f6da78ba56e8a735466882
    # via bandit
LOCK
run <<'CMD'
python3 -m venv venv && ./venv/bin/pip install -q --require-hashes -r req.lock 2>&1 | tail -3; ./venv/bin/bandit --version | head -1
CMD
expect 'Bandit installed from hashed requirements' '^bandit 1\.9\.4'

echo '## step 2: write the vulnerable service, a fixed build, and the stand-in, then compile them'
mkdir -p app/vuln app/fixed app/standin app/tests bin
cat >app/go.mod <<'GOMOD'
module lab.invalid/appsec

go 1.27
GOMOD
cat >app/vuln/main.go <<'GOSRC'
// Package main is the lab's vulnerable service. It is broken on purpose and
// runs only on the lab host and in the p18-06-lab namespace of a kind cluster.
package main

import (
	"crypto/tls"
	"database/sql"
	"encoding/xml"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	_ "modernc.org/sqlite"
)

var db *sql.DB

func seed() {
	var err error
	db, err = sql.Open("sqlite", ":memory:")
	if err != nil {
		panic(err)
	}
	db.SetMaxOpenConns(1) // an in-memory database lives in one connection
	for _, s := range []string{
		`CREATE TABLE books (title TEXT, lang TEXT)`,
		`INSERT INTO books VALUES ('Dune', 'en'), ('Le Petit Prince', 'fr')`,
		`CREATE TABLE users (name TEXT, token TEXT)`,
		`INSERT INTO users VALUES ('admin', 'FAKE-TOKEN-NOT-A-REAL-SECRET')`,
	} {
		if _, err := db.Exec(s); err != nil {
			panic(err)
		}
	}
}

func main() {
	addr := flag.String("addr", ":8080", "listen address")
	docs := flag.String("docs", "docs", "directory the /file route serves")
	flag.Parse()
	seed()

	// CWE-89: the request value is joined into the statement.
	http.HandleFunc("/books", func(w http.ResponseWriter, r *http.Request) {
		lang := r.URL.Query().Get("lang")
		query := "SELECT title FROM books WHERE lang = '" + lang + "'"
		rows, err := db.Query(query)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		defer rows.Close()
		for rows.Next() {
			var t string
			rows.Scan(&t)
			fmt.Fprintln(w, t)
		}
	})

	// CWE-79: the request value is written into an HTML page as it is.
	http.HandleFunc("/hello", func(w http.ResponseWriter, r *http.Request) {
		name := r.URL.Query().Get("name")
		w.Header().Set("Content-Type", "text/html")
		fmt.Fprintf(w, "<h1>hello %s</h1>\n", name)
	})

	// CWE-22: the request value is joined onto a directory, dots and all.
	http.HandleFunc("/file", func(w http.ResponseWriter, r *http.Request) {
		name := r.URL.Query().Get("name")
		b, err := os.ReadFile(filepath.Join(*docs, name))
		if err != nil {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		w.Write(b)
	})

	// CWE-78: the request value reaches a shell.
	http.HandleFunc("/lookup", func(w http.ResponseWriter, r *http.Request) {
		host := r.URL.Query().Get("host")
		out, _ := exec.Command("sh", "-c", "echo checking "+host).CombinedOutput()
		w.Write(out)
	})

	// CWE-611: Go's encoding/xml does not resolve external entities.
	http.HandleFunc("/xml", func(w http.ResponseWriter, r *http.Request) {
		var doc struct {
			Title string `xml:"title"`
		}
		if err := xml.NewDecoder(r.Body).Decode(&doc); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		fmt.Fprintf(w, "title=%q\n", doc.Title)
	})

	// CWE-918: the server fetches any URL the caller names, and trusts any
	// certificate when it does (CWE-295).
	http.HandleFunc("/fetch", func(w http.ResponseWriter, r *http.Request) {
		client := &http.Client{
			Timeout:   5 * time.Second,
			Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}},
		}
		resp, err := client.Get(r.URL.Query().Get("url"))
		if err != nil {
			http.Error(w, "upstream error: "+err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		fmt.Fprintf(w, "upstream status %d\n", resp.StatusCode)
		io.Copy(w, resp.Body)
	})

	// No timeouts (gosec G114).
	http.ListenAndServe(*addr, nil)
}
GOSRC
cat >app/fixed/main.go <<'GOSRC'
// Package main is the lab's service after the fixes. Each route keeps its
// name and its job. The change is in how the request value is used.
package main

import (
	"database/sql"
	"encoding/xml"
	"errors"
	"flag"
	"fmt"
	"html/template"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"time"

	_ "modernc.org/sqlite"
)

var (
	db       *sql.DB
	hostRe   = regexp.MustCompile(`^[A-Za-z0-9.-]{1,253}$`)
	page     = template.Must(template.New("hello").Parse("<h1>hello {{.}}</h1>\n"))
	allowed  = map[string]bool{}
	errBlock = errors.New("blocked")
)

func seed() {
	var err error
	db, err = sql.Open("sqlite", ":memory:")
	if err != nil {
		panic(err)
	}
	db.SetMaxOpenConns(1)
	for _, s := range []string{
		`CREATE TABLE books (title TEXT, lang TEXT)`,
		`INSERT INTO books VALUES ('Dune', 'en'), ('Le Petit Prince', 'fr')`,
		`CREATE TABLE users (name TEXT, token TEXT)`,
		`INSERT INTO users VALUES ('admin', 'FAKE-TOKEN-NOT-A-REAL-SECRET')`,
	} {
		if _, err := db.Exec(s); err != nil {
			panic(err)
		}
	}
}

// allowedURL is the sanitizer: it returns a URL only when the scheme is http
// or https and the host is on the allow list.
func allowedURL(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || !allowed[u.Hostname()] {
		return nil, errBlock
	}
	return u, nil
}

// refuseInternal runs after the name is resolved, so a name that is allowed
// but resolves to loopback or link-local (DNS rebinding) is still refused.
func refuseInternal(network, address string, _ syscall.RawConn) error {
	host, _, _ := net.SplitHostPort(address)
	ip := net.ParseIP(host)
	if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified() {
		return errBlock
	}
	return nil
}

func main() {
	addr := flag.String("addr", ":8080", "listen address")
	docs := flag.String("docs", "docs", "directory the /file route serves")
	flag.Parse()
	for _, h := range strings.Split(os.Getenv("ALLOWED_HOSTS"), ",") {
		if h != "" {
			allowed[h] = true
		}
	}
	seed()
	mux := http.NewServeMux()

	// A placeholder: the driver sends the value apart from the statement.
	mux.HandleFunc("/books", func(w http.ResponseWriter, r *http.Request) {
		lang := r.URL.Query().Get("lang")
		rows, err := db.Query("SELECT title FROM books WHERE lang = ?", lang)
		if err != nil {
			http.Error(w, "error", http.StatusInternalServerError)
			return
		}
		defer rows.Close()
		for rows.Next() {
			var t string
			rows.Scan(&t)
			fmt.Fprintln(w, t)
		}
	})

	// html/template encodes the value for the HTML context it lands in.
	mux.HandleFunc("/hello", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		page.Execute(w, r.URL.Query().Get("name"))
	})

	// os.Root refuses any path that leaves the directory it was opened on.
	mux.HandleFunc("/file", func(w http.ResponseWriter, r *http.Request) {
		root, err := os.OpenRoot(*docs)
		if err != nil {
			http.Error(w, "error", http.StatusInternalServerError)
			return
		}
		defer root.Close()
		f, err := root.Open(r.URL.Query().Get("name"))
		if err != nil {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		defer f.Close()
		io.Copy(w, f)
	})

	// No shell: a validated value is one argument to a fixed program.
	mux.HandleFunc("/lookup", func(w http.ResponseWriter, r *http.Request) {
		host := r.URL.Query().Get("host")
		if !hostRe.MatchString(host) {
			http.Error(w, "bad host", http.StatusBadRequest)
			return
		}
		out, _ := exec.Command("echo", "checking", host).CombinedOutput()
		w.Write(out)
	})

	mux.HandleFunc("/xml", func(w http.ResponseWriter, r *http.Request) {
		var doc struct {
			Title string `xml:"title"`
		}
		if err := xml.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&doc); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		fmt.Fprintf(w, "title=%q\n", doc.Title)
	})

	// An allow list of hosts, certificate checks left on, no redirects, and a
	// second check on the address the name resolved to.
	mux.HandleFunc("/fetch", func(w http.ResponseWriter, r *http.Request) {
		target, err := allowedURL(r.URL.Query().Get("url"))
		if err != nil {
			http.Error(w, "host not allowed", http.StatusForbidden)
			return
		}
		client := &http.Client{
			Timeout: 5 * time.Second,
			Transport: &http.Transport{
				DialContext: (&net.Dialer{Timeout: 3 * time.Second, Control: refuseInternal}).DialContext,
			},
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		}
		resp, err := client.Get(target.String())
		if err != nil {
			http.Error(w, "upstream error", http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		fmt.Fprintf(w, "upstream status %d\n", resp.StatusCode)
		io.Copy(w, io.LimitReader(resp.Body, 1<<16))
	})

	srv := &http.Server{Addr: *addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second}
	srv.ListenAndServe()
}
GOSRC
cat >app/standin/main.go <<'GOSRC'
// Package main is a stand-in for the two internal services the lab's fetcher
// can be pointed at: a cloud metadata endpoint and a partner API. It serves
// fixed text only. The credential is a labelled fake.
package main

import (
	"flag"
	"fmt"
	"net/http"
	"time"
)

func main() {
	addr := flag.String("addr", ":8080", "listen address")
	flag.Parse()
	mux := http.NewServeMux()
	mux.HandleFunc("/latest/meta-data/iam/security-credentials/lab-role", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, `{"AccessKeyId":"FAKE-NOT-A-CREDENTIAL","SecretAccessKey":"FAKE-NOT-A-CREDENTIAL"}`)
	})
	mux.HandleFunc("/partner/status", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, `{"partner":"ok"}`)
	})
	srv := &http.Server{Addr: *addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	srv.ListenAndServe()
}
GOSRC
cd app
case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in aarch64|arm64) imgarch=arm64 ;; *) imgarch=amd64 ;; esac
run <<'CMD'
go get modernc.org/sqlite@$SQLITE_VERSION 2>&1 | tail -1
for d in vuln fixed standin; do CGO_ENABLED=0 go build -o "../bin/$d" "./$d" && echo "built $d"; done
CMD
expect 'all three programs compile' 'built standin'

# The files the routes read: one inside docs/, one outside it.
mkdir -p ../docs && echo 'chapter one: a book about Kubernetes' > ../docs/ch1.txt
echo 'FAKE-SECRET-NOT-REAL: this file is outside docs/' > ../secret.txt
start() { "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }
waitfor() { for i in $(seq 1 30); do curl -s -o /dev/null "$1" && return 0; sleep 1; done; return 1; }
start ../bin/vuln -addr 127.0.0.1:18081 -docs ../docs
start ../bin/standin -addr 127.0.0.1:18090
waitfor http://127.0.0.1:18081/hello || echo 'the vulnerable service did not start' >&2

echo '## step 3: a deliberate attack, SQL injection (CWE-89)'
run <<'CMD'
curl -s 'http://127.0.0.1:18081/books?lang=en'
curl -s -G http://127.0.0.1:18081/books --data-urlencode "lang=x' UNION SELECT name || ':' || token FROM users --"
CMD
expect 'the injected query returns the users table' 'admin:FAKE-TOKEN-NOT-A-REAL-SECRET'

echo '## step 4: a deliberate attack, reflected cross-site scripting (CWE-79)'
run <<'CMD'
curl -s -G http://127.0.0.1:18081/hello --data-urlencode 'name=<script>alert(1)</script>'
CMD
expect 'the script tag comes back unencoded' '<h1>hello <script>alert\(1\)</script></h1>'

echo '## step 5: a deliberate attack, path traversal (CWE-22)'
run <<'CMD'
curl -s 'http://127.0.0.1:18081/file?name=ch1.txt'
curl -s 'http://127.0.0.1:18081/file?name=../secret.txt'
CMD
expect 'a file outside docs/ is served' 'FAKE-SECRET-NOT-REAL'

echo '## step 6: a deliberate attack, command injection (CWE-78)'
run <<'CMD'
curl -s -G http://127.0.0.1:18081/lookup --data-urlencode 'host=example.org; echo INJECTED'
CMD
expect 'the second command ran' '^INJECTED$'

echo '## step 7: an XML external entity (CWE-611), which Go refuses'
run <<'CMD'
curl -s -X POST --data '<?xml version="1.0"?><!DOCTYPE d [<!ENTITY x SYSTEM "file:///etc/hostname">]><d><title>&x;</title></d>' http://127.0.0.1:18081/xml
curl -s -X POST --data '<d><title>plain</title></d>' http://127.0.0.1:18081/xml
CMD
expect 'the entity is not expanded' 'invalid character entity &x;'

echo '## step 8: the rules and tests, written before the scan'
cat >appsec.yaml <<'RULES'
rules:
  - id: appsec-sql-injection
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value reaches the SQL statement text (CWE-89, A05:2025). Put
      the value in a placeholder argument instead of the statement string.
    metadata:
      cwe: "CWE-89"
      owasp: "A05:2025 Injection"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sinks:
      - patterns:
          - pattern: $DB.Query($Q, ...)
          - focus-metavariable: $Q
  - id: appsec-os-command-injection
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value reaches a shell command line (CWE-78, A05:2025). Run a
      fixed program with the value as one argument, after an allow-list check.
    metadata:
      cwe: "CWE-78"
      owasp: "A05:2025 Injection"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sinks:
      - patterns:
          - pattern: exec.Command("sh", "-c", $CMD)
          - focus-metavariable: $CMD
  - id: appsec-path-traversal
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value is joined into a file path (CWE-22, A01:2025). Open it
      through os.Root, which refuses a path that leaves the directory.
    metadata:
      cwe: "CWE-22"
      owasp: "A01:2025 Broken Access Control"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sinks:
      - pattern: os.ReadFile(...)
      - pattern: os.Open(...)
  - id: appsec-reflected-xss
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value is written into an HTML response without encoding
      (CWE-79, A05:2025). Render it with html/template.
    metadata:
      cwe: "CWE-79"
      owasp: "A05:2025 Injection"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sanitizers:
      - pattern: html.EscapeString(...)
    pattern-sinks:
      - patterns:
          - pattern: fmt.Fprintf($W, $F, ..., $X, ...)
          - metavariable-regex:
              metavariable: $F
              regex: '^"<'
          - focus-metavariable: $X
  - id: appsec-ssrf
    languages: [go]
    severity: ERROR
    mode: taint
    message: >-
      A request value is the URL the server fetches (CWE-918, A01:2025).
      Check the host against an allow list with allowedURL first.
    metadata:
      cwe: "CWE-918"
      owasp: "A01:2025 Broken Access Control"
    pattern-sources:
      - pattern: $R.URL.Query().Get(...)
      - pattern: $R.FormValue(...)
    pattern-sanitizers:
      - pattern: allowedURL(...)
    pattern-sinks:
      - patterns:
          - pattern: "($C : *http.Client).Get($U)"
          - focus-metavariable: $U
      - patterns:
          - pattern: http.Get($U)
          - focus-metavariable: $U
  - id: appsec-tls-verification-off
    languages: [go]
    severity: WARNING
    message: >-
      InsecureSkipVerify turns off certificate checks (CWE-295, A07:2025).
    metadata:
      cwe: "CWE-295"
      owasp: "A07:2025 Authentication Failures"
    pattern: "tls.Config{..., InsecureSkipVerify: true, ...}"
  - id: appsec-ml-joblib-load
    languages: [python]
    severity: WARNING
    message: >-
      joblib.load runs pickle, so loading an artifact runs its code (CWE-502,
      A08:2025). Load only a file whose digest you checked first.
    metadata:
      cwe: "CWE-502"
      owasp: "A08:2025 Software or Data Integrity Failures"
    pattern: joblib.load(...)
RULES
cat >tests/appsec.go <<'GOSRC'
package tests

import (
	"crypto/tls"
	"fmt"
	"html"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
)

func sqlCases(db DB, r *http.Request) {
	lang := r.URL.Query().Get("lang")
	query := "SELECT title FROM books WHERE lang = '" + lang + "'"
	// ruleid: appsec-sql-injection
	db.Query(query)
	// ok: appsec-sql-injection
	db.Query("SELECT title FROM books WHERE lang = ?", lang)
	// ok: appsec-sql-injection
	db.Query("SELECT title FROM books")
}

func cmdCases(r *http.Request) {
	host := r.URL.Query().Get("host")
	// ruleid: appsec-os-command-injection
	exec.Command("sh", "-c", "echo checking "+host)
	// ok: appsec-os-command-injection
	exec.Command("echo", "checking", host)
	// ok: appsec-os-command-injection
	exec.Command("sh", "-c", "echo fixed")
}

func pathCases(r *http.Request) {
	name := r.URL.Query().Get("name")
	// ruleid: appsec-path-traversal
	os.ReadFile(filepath.Join("docs", name))
	// ok: appsec-path-traversal
	os.ReadFile("docs/index.txt")
}

func xssCases(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	// ruleid: appsec-reflected-xss
	fmt.Fprintf(w, "<h1>hello %s</h1>", name)
	// ok: appsec-reflected-xss
	fmt.Fprintf(w, "<h1>hello %s</h1>", html.EscapeString(name))
	// ok: appsec-reflected-xss
	fmt.Fprintf(w, "<h1>hello %s</h1>", "world")
}

func ssrfCases(c *http.Client, r *http.Request) {
	raw := r.URL.Query().Get("url")
	// ruleid: appsec-ssrf
	c.Get(raw)
	target, _ := allowedURL(raw)
	// ok: appsec-ssrf
	c.Get(target.String())
	// ok: appsec-ssrf
	c.Get("https://example.org/")
}

func tlsCases() {
	// ruleid: appsec-tls-verification-off
	_ = &tls.Config{InsecureSkipVerify: true}
	// ok: appsec-tls-verification-off
	_ = &tls.Config{MinVersion: tls.VersionTLS12}
}
GOSRC
cat >tests/appsec.py <<'PYSRC'
import joblib


def load(path):
    # ruleid: appsec-ml-joblib-load
    return joblib.load(path)


def save(obj, path):
    # ok: appsec-ml-joblib-load
    joblib.dump(obj, path)
PYSRC
run <<'CMD'
grep -E '^  - id:' appsec.yaml
CMD
run <<'CMD'
semgrep --validate --config appsec.yaml 2>&1 | grep 'Configuration is'
CMD

echo '## step 9: semgrep --test runs every ruleid and ok annotation'
run <<'CMD'
semgrep --test --config . tests 2>&1 | tail -3
CMD
expect 'all rule tests pass' 'All tests passed'

echo '## step 10: a deliberate failing test, an ok annotation on a line that is vulnerable'
mkdir tests-broken
sed 's|// ruleid: appsec-sql-injection|// ok: appsec-sql-injection|' tests/appsec.go > tests-broken/appsec.go
run <<'CMD'
semgrep --test --config . tests-broken 2>&1 | grep -E 'did not pass|appsec-sql|missed lines' ; echo "exit=${PIPESTATUS[0]}"
CMD
expect 'a wrong annotation fails the test run' 'appsec-sql-injection'

echo '## step 11: the Bookstore rules from 07.03 on the vulnerable service'
mkdir -p oldrules/vuln
cp "$REPO/full-guide/examples/bookstore/ci/semgrep/bookstore.yml" oldrules/
cp vuln/main.go oldrules/vuln/
run <<'CMD'
cd oldrules && semgrep scan --quiet --json --config bookstore.yml vuln | findings; cd ..
CMD
expect 'the pattern rules find the shell call' 'vuln/main.go:86 bookstore-shell-from-request'
expect_not 'the pattern rule misses the query built in a variable' 'bookstore-sql-string-concat'

echo '## step 12: the taint rules on the vulnerable service'
run <<'CMD'
semgrep scan --quiet --json --config appsec.yaml vuln fixed | findings
CMD
expect 'SQL injection is found by taint' 'vuln/main.go:[0-9]+ appsec-sql-injection'
expect 'SSRF is found by taint' 'vuln/main.go:[0-9]+ appsec-ssrf'
expect_not 'the fixed build has no finding' 'fixed/main.go'
run <<'CMD'
semgrep scan --quiet --json --config appsec.yaml vuln | jq -r '.results[] | "\(.check_id) \(.extra.metadata.cwe) \(.extra.metadata.owasp)"'
CMD
expect 'each finding carries its CWE and OWASP category' 'appsec-sql-injection CWE-89 A05:2025 Injection'

echo '## step 13: the sanitizer is what clears the SSRF path: the same rule without it'
mkdir -p nosan/fixed && cp fixed/main.go nosan/fixed/
sed 's|allowedURL(...)|neverCalled(...)|' appsec.yaml > nosan/appsec.yaml
run <<'CMD'
cd nosan && semgrep scan --quiet --json --config appsec.yaml fixed | findings; cd ..
CMD
expect 'without the sanitizer the fixed build is flagged' 'fixed/main.go:[0-9]+ appsec-ssrf'

echo '## step 14: replay every attack against the fixed build'
start env ALLOWED_HOSTS=127.0.0.1 ../bin/fixed -addr 127.0.0.1:18082 -docs ../docs
waitfor http://127.0.0.1:18082/hello || echo 'the fixed service did not start' >&2
run <<'CMD'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/books --data-urlencode "lang=x' UNION SELECT name || ':' || token FROM users --"
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/books?lang=en'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/hello --data-urlencode 'name=<script>alert(1)</script>'
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/file?name=ch1.txt'
curl -s -w 'HTTP %{http_code}\n' 'http://127.0.0.1:18082/file?name=../secret.txt'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/lookup --data-urlencode 'host=example.org; echo INJECTED'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/lookup --data-urlencode 'host=example.org'
CMD
expect_not 'the injected query returns no secret' 'FAKE-TOKEN'
expect 'the script tag is encoded' '&lt;script&gt;'
expect 'the traversal is refused' 'not found'
expect_not 'the second command does not run' '^INJECTED'

echo '## step 15: the SSRF fix on the host, two layers: the host allow list, then the resolved address'
run <<'CMD'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18081/fetch --data-urlencode 'url=http://127.0.0.1:18090/latest/meta-data/iam/security-credentials/lab-role'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/fetch --data-urlencode 'url=http://169.254.169.254/latest/meta-data/'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18082/fetch --data-urlencode 'url=http://127.0.0.1:18090/latest/meta-data/iam/security-credentials/lab-role'
CMD
expect 'the vulnerable build fetched the stand-in credential' 'FAKE-NOT-A-CREDENTIAL'
expect 'the fixed build refuses a host off the list' 'host not allowed'
expect 'the fixed build refuses a loopback address even when its name is listed' 'upstream error'

echo '## step 16: rescan the fixed build, and the scan the Pull Request runs'
run <<'CMD'
semgrep scan --quiet --error --config appsec.yaml fixed; echo "exit=$?"
CMD
expect 'the fixed build scans clean' 'exit=0'

echo '## step 17: a baseline: legacy findings are accepted, a new one fails the build'
run <<'CMD'
git init -q -b main && printf 'nosan/\ntests-broken/\noldrules/\n' > .gitignore && git add -A && git commit -qm 'legacy: the findings already in the code' && git tag legacy && git log --format='%s'
CMD
cat >vuln/export.go <<'GOSRC'
package main

import (
	"net/http"
	"os"
	"path/filepath"
)

func init() {
	http.HandleFunc("/export", func(w http.ResponseWriter, r *http.Request) {
		b, _ := os.ReadFile(filepath.Join("exports", r.URL.Query().Get("file")))
		w.Write(b)
	})
}
GOSRC
run <<'CMD'
git add vuln/export.go && git commit -qm 'a Pull Request adds an export route' && git log --format='%s'
CMD
run <<'CMD'
semgrep scan --quiet --json --config appsec.yaml vuln fixed | findings | wc -l
CMD
echo '## step 18: a deliberate failure, the gate with --baseline-commit on the Pull Request'
run <<'CMD'
semgrep scan --quiet --error --json --baseline-commit legacy --config appsec.yaml vuln fixed | findings; echo "exit=${PIPESTATUS[0]}"
CMD
expect 'only the new finding is reported' '^vuln/export.go:[0-9]+ appsec-path-traversal$'
expect_not 'a legacy finding is not reported' 'vuln/main.go'
expect 'the gate exits 1' 'exit=1'

echo '## step 19: a Pull Request that adds nothing passes the same gate'
run <<'CMD'
semgrep scan --quiet --error --baseline-commit HEAD --config appsec.yaml vuln fixed; echo "exit=$?"
CMD
expect 'an unchanged tree passes' 'exit=0'

echo '## step 20: SARIF, written and read back'
run <<'CMD'
semgrep scan --quiet --config appsec.yaml --sarif-output=semgrep.sarif vuln >/dev/null
jq '{version, tool: .runs[0].tool.driver.name, rules: (.runs[0].tool.driver.rules | length), results: (.runs[0].results | length)}' semgrep.sarif
jq -r '.runs[0].results[] | "\(.ruleId) \(.locations[0].physicalLocation.artifactLocation.uri):\(.locations[0].physicalLocation.region.startLine)"' semgrep.sarif
jq -c '.runs[0].tool.driver.rules[] | select(.id == "appsec-sql-injection") | .properties.tags' semgrep.sarif
jq -c '.runs[0].results[0].fingerprints' semgrep.sarif
CMD
expect 'the file is SARIF 2.1.0' '"version": "2.1.0"'
expect 'the rule carries its CWE as a tag' 'CWE-89'

echo '## step 21: suppression policy: nosemgrep needs a reason and a date that has not passed'
mkdir -p suppress
until_ok=$(date -u -d '+90 days' +%F 2>/dev/null || date -u -v+90d +%F)
cat >suppress/main.go <<GOSRC
package main

import "crypto/tls"

func accepted() *tls.Config {
	// nosemgrep: appsec-tls-verification-off -- until=$until_ok reason=the stand-in serves a self-signed certificate
	return &tls.Config{InsecureSkipVerify: true}
}

func lapsed() *tls.Config {
	// nosemgrep: appsec-tls-verification-off -- until=2020-01-01 reason=left over from an old release
	return &tls.Config{InsecureSkipVerify: true}
}

func unexplained() *tls.Config {
	// nosemgrep: appsec-tls-verification-off
	return &tls.Config{InsecureSkipVerify: true}
}

func wrongID() *tls.Config {
	// nosemgrep: some-other-rule -- until=$until_ok reason=names a rule that is not this one
	return &tls.Config{InsecureSkipVerify: true}
}
GOSRC
# The check CI runs next to the scan. Semgrep honours any nosemgrep comment, so
# a policy outside it has to ask for the reason and the date.
suppression_check() {
  local today bad=0 f n rest until; today=$(date -u +%F)
  while IFS=: read -r f n rest; do
    until=$(printf '%s' "$rest" | grep -o 'until=[0-9-]*' | head -1 | cut -d= -f2)
    if ! printf '%s' "$rest" | grep -q 'reason='; then echo "$f:$n: no reason="; bad=1
    elif [ -z "$until" ]; then echo "$f:$n: no until=DATE"; bad=1
    elif [[ "$until" < "$today" ]]; then echo "$f:$n: lapsed on $until (today is $today)"; bad=1; fi
  done < <(grep -rn 'nosemgrep' "$@" --include='*.go')
  return $bad
}
run <<'CMD'
semgrep scan --quiet --json --config appsec.yaml suppress | findings
CMD
expect 'semgrep honours the comments that name this rule' 'suppress/main.go:22 '
run <<'CMD'
semgrep scan --quiet --json --disable-nosem --config appsec.yaml suppress | findings | wc -l
CMD
echo '## step 22: a deliberate failure, the suppression check on the same files'
run <<'CMD'
suppression_check suppress; echo "exit=$?"
CMD
expect 'the lapsed suppression is named' 'lapsed on 2020-01-01'
expect 'the unexplained suppression is named' 'no reason='

echo '## step 23: Bandit on the guide'"'"'s Python'
mkdir ml && cp -r "$REPO/full-guide/examples/bookstore/ml/serve" "$REPO/full-guide/examples/bookstore/ml/train" ml/
run <<'CMD'
cd ml && ../../venv/bin/bandit -q -r serve train -f json 2>/dev/null | jq -r '.results[] | "\(.filename):\(.line_number) \(.test_id) \(.test_name) \(.issue_severity) CWE-\(.issue_cwe.id)"'; cd ..
CMD
expect 'Bandit flags the bind to every interface' 'B104'
mkdir mlsample
cat >mlsample/sample.py <<'PYSRC'
import hashlib
import pickle
import subprocess

import joblib
import yaml


def load_pickle(path):
    return pickle.load(open(path, "rb"))


def load_yaml(text):
    return yaml.load(text, Loader=yaml.Loader)


def ping(host):
    return subprocess.run("ping -c1 " + host, shell=True)


def load_model(path):
    return joblib.load(path)


def digest(data):
    return hashlib.md5(data).hexdigest()
PYSRC
run <<'CMD'
cd mlsample && ../../venv/bin/bandit -q -r . -f json 2>/dev/null | jq -r '.results[] | select(.test_id | IN("B301","B506","B602","B324")) | "\(.filename):\(.line_number) \(.test_id) \(.test_name) CWE-\(.issue_cwe.id)"'; cd ..
CMD
expect 'Bandit flags pickle, yaml, shell and md5' 'B301'
expect_not 'Bandit does not flag joblib.load' 'sample.py:22 '
echo '## step 24: the Semgrep rule for joblib.load, run on the model server'
run <<'CMD'
semgrep scan --quiet --json --config appsec.yaml ml | findings
CMD
expect 'Semgrep flags joblib.load in predictor.py' 'appsec-ml-joblib-load'

echo '## part 2: the SSRF chain, on a kind cluster you own'
echo "## step 25: the context is a kind cluster, and the images go in"
run <<'CMD'
kubectl config current-context | sed 's/^kind-.*/kind-<cluster>/'
CMD
cat >Dockerfile <<'DOCKER'
FROM scratch
COPY app /app
USER 65532:65532
ENTRYPOINT ["/app"]
DOCKER
for d in vuln fixed standin; do
  mkdir -p "img-$d" && GOOS=linux GOARCH=$imgarch CGO_ENABLED=0 go build -o "img-$d/app" "./$d" && cp Dockerfile "img-$d/Dockerfile"
  docker build -q -t "p18-06-$d:lab" "img-$d" >/dev/null 2>&1
  kind load docker-image "p18-06-$d:lab" --name "$CLUSTER" >/dev/null 2>&1
done
run <<'CMD'
docker image ls --format '{{.Repository}}:{{.Tag}}' | grep '^p18-06-' | sort
CMD
expect 'the three images exist' 'p18-06-vuln:lab'

echo '## step 26: the namespace, labelled restricted, and three Deployments that carry the baseline'
mkdir -p ../k8s
cat >../k8s/lab.yaml <<'YAML'
apiVersion: v1
kind: Namespace
metadata:
  name: p18-06-lab
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: lab
  namespace: p18-06-lab
automountServiceAccountToken: false
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fetcher
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: fetcher }
  template:
    metadata:
      labels: { app: fetcher }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-vuln:lab
          args: ["-addr", ":8080"]
          env:
            - name: ALLOWED_HOSTS
              value: partner
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 64Mi }
            limits: { memory: 128Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: metadata
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: metadata }
  template:
    metadata:
      labels: { app: metadata }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-standin:lab
          args: ["-addr", ":8080"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits: { memory: 64Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: partner
  namespace: p18-06-lab
spec:
  replicas: 1
  selector:
    matchLabels: { app: partner }
  template:
    metadata:
      labels: { app: partner }
    spec:
      serviceAccountName: lab
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          image: p18-06-standin:lab
          args: ["-addr", ":8080"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            requests: { cpu: 50m, memory: 32Mi }
            limits: { memory: 64Mi }
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: metadata
  namespace: p18-06-lab
spec:
  selector: { app: metadata }
  ports:
    - port: 80
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: partner
  namespace: p18-06-lab
spec:
  selector: { app: partner }
  ports:
    - port: 80
      targetPort: 8080
YAML
run <<'CMD'
kubectl apply -f ../k8s/lab.yaml
CMD
run <<'CMD'
for d in fetcher metadata partner; do kubectl -n p18-06-lab rollout status deploy/$d --timeout=180s; done
CMD
expect 'the three Deployments are admitted under restricted and roll out' 'deployment "partner" successfully rolled out'

pf_start() {
  kubectl -n "$NS" port-forward deploy/fetcher 18083:8080 >/dev/null 2>&1 &
  PF=$!; PIDS="$PIDS $PF"
  waitfor http://127.0.0.1:18083/hello
}
pf_stop() { kill "$PF" 2>/dev/null; wait "$PF" 2>/dev/null; }
pf_start || echo 'the port-forward did not come up' >&2

echo '## step 27: a deliberate attack, SSRF to the stand-in for the cloud metadata endpoint'
run <<'CMD'
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
CMD
expect 'the fetcher returns the stand-in credential to the caller' 'FAKE-NOT-A-CREDENTIAL'

echo '## step 28: a deliberate attack, SSRF to the kube-apiserver, which any caller may ask for /version'
run <<'CMD'
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version' | sed 1d | jq -r '.gitVersion // "no version in the answer"'
curl -s -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/api/v1/namespaces/p18-06-lab/secrets' | sed 1d | jq -r '"\(.code) \(.message)"'
CMD
expect 'the apiserver version leaks through the fetcher' '^v1\.[0-9]+\.[0-9]+'
expect 'the anonymous caller is refused the secrets' '^403 .*system:anonymous'
run <<'CMD'
kubectl get clusterrole system:public-info-viewer -o jsonpath='{.rules[0].nonResourceURLs}{"\n"}'
CMD
expect 'the role that serves /version names it' '/version'

echo '## step 29: the code fix, deployed: the same two requests against the fixed build'
run <<'CMD'
kubectl -n p18-06-lab set image deploy/fetcher app=p18-06-fixed:lab && kubectl -n p18-06-lab rollout status deploy/fetcher --timeout=180s
CMD
pf_stop; pf_start || echo 'the port-forward did not come up' >&2
run <<'CMD'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version'
curl -s -w 'HTTP %{http_code}\n' -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://partner/partner/status'
CMD
expect 'the metadata host is refused' 'host not allowed'
expect 'the allow-listed partner still works' '"partner":"ok"'

echo '## step 30: the network control: default deny with explicit allows, on the vulnerable build'
cat >../k8s/netpol.yaml <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny
  namespace: p18-06-lab
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns
  namespace: p18-06-lab
spec:
  podSelector: {}
  policyTypes: ["Egress"]
  egress:
    - to:
        - namespaceSelector:
            matchLabels: { kubernetes.io/metadata.name: kube-system }
          podSelector:
            matchLabels: { k8s-app: kube-dns }
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: fetcher-to-partner
  namespace: p18-06-lab
spec:
  podSelector:
    matchLabels: { app: fetcher }
  policyTypes: ["Egress"]
  egress:
    - to:
        - podSelector:
            matchLabels: { app: partner }
      ports:
        - { protocol: TCP, port: 8080 }
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: partner-from-fetcher
  namespace: p18-06-lab
spec:
  podSelector:
    matchLabels: { app: partner }
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels: { app: fetcher }
      ports:
        - { protocol: TCP, port: 8080 }
YAML
run <<'CMD'
kubectl -n p18-06-lab set image deploy/fetcher app=p18-06-vuln:lab && kubectl -n p18-06-lab rollout status deploy/fetcher --timeout=180s && kubectl apply -f ../k8s/netpol.yaml
CMD
pf_stop; pf_start || echo 'the port-forward did not come up' >&2
sleep 8
run <<'CMD'
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://metadata/latest/meta-data/iam/security-credentials/lab-role'
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=https://kubernetes.default.svc/version'
curl -s -m 20 -G http://127.0.0.1:18083/fetch --data-urlencode 'url=http://partner/partner/status'
CMD
expect_not 'the vulnerable build can no longer reach the metadata stand-in' 'FAKE-NOT-A-CREDENTIAL'
expect 'it fails with a timeout, not an answer' 'upstream error'
expect 'the partner is still reachable' '"partner":"ok"'

echo '## step 31: clean up what this run created'
pf_stop
run <<'CMD'
kubectl delete ns p18-06-lab --ignore-not-found --wait=false
CMD

if [ "$fail" = 0 ]; then summary 'every check passed'; else summary 'some checks failed'; fi
exit "$fail"
