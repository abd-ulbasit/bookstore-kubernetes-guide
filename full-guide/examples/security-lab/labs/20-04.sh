#!/usr/bin/env bash
# Chapter 20.04: a streaming service with gRPC and client certificates. Tier A.
# Steps 1 to 15 need no cluster: the server and its client are two Go programs
# on 127.0.0.1. Step 16 runs the service on a kind cluster that the script
# creates, p20-04-kind, and deletes on exit.
#
# Run it on Linux or macOS. Step 16 needs Docker with a local engine; the script
# refuses a remote one. It needs curl, openssl, tar, ports 7443, 7444, 7453,
# 7454, 7543 and 17443 free and about 4 GB of disk. Go, buf, grpcurl, kind and kubectl
# are downloaded at pinned releases and checked against their SHA-256; Go
# modules are verified against go.sum. It works on a copy of the module in a
# temporary directory, makes throwaway certificate authorities there, never
# prints a key and removes the directory on exit. Nothing reaches a cloud.
#
# The kind cluster is disposable, so its etcd runs without fsync. Do not copy
# that setting.
#
# What it shows:
#   1  the tools, then the module's tests with the race detector
#   2  the contract: lint, and a check that the generated code is current
#   3  a new field and an old client
#   4  a reused field number: an old client reads a wrong value and no error
#   5  buf breaking, by category
#   6  TLS that checks the server only
#   7  client certificates, and five refusals
#   8  reflection off
#   9  certificates renewed and a CA replaced without a restart
#  10  a stream that outlives its certificate, and the bound on it
#  11  one stopped reader, under four policies
#  12  shutdown with a stream that never ends
#  13  keepalive pings against the server's enforcement policy
#  14  resume after a restart
#  15  the rebuild exercise's check
#  16  Kubernetes: certificates from a Secret, renewed under a running Pod
#
# Steps labelled deliberate fail or misbehave on purpose. Nothing is insecure on
# purpose in the cluster. LAB_ONLY="3 4" runs only those steps, with their setup.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAILED: $1" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
MODULE="$REPO/full-guide/examples/services/stockwatch"
PSA="$REPO/full-guide/examples/security-lab/kind/pod-security-admission.yaml"
KINDCFG="$REPO/full-guide/examples/security-lab/kind/cluster-restricted-default.yaml"
[ -f "$MODULE/go.mod" ] && [ -f "$KINDCFG" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
for t in curl openssl tar; do command -v $t >/dev/null 2>&1 || { echo "$t is not installed" >&2; exit 2; }; done

CC=p20-04-kind NS=p20-04-stock IMG=p20-04-stockwatch:lab
STEPS=${LAB_ONLY:-1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16}
# Step 16 makes a kind cluster: it needs Docker, and only a local engine.
case " $STEPS " in *" 16 "*)
  command -v docker >/dev/null 2>&1 || { echo "docker is not installed" >&2; exit 2; }
  case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
  case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
  docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
esac
work=$(mktemp -d) || exit 1
SERVER='' SERVER2='' PF='' made=0 built=0
cleanup() {
  for p in $SERVER $SERVER2 $PF; do kill -9 "$p" 2>/dev/null; done
  wait 2>/dev/null
  [ "$made" = 1 ] && kind delete cluster --name "$CC" >/dev/null 2>&1
  [ "$built" = 1 ] && docker rmi "$IMG" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# get NAME URL PIN PUBLISHED_URL PUBLISHED_FILENAME DEST: the file must match the
# pin, and the pin the checksum the release publishes. Any failure removes the
# file and ends the run before it is used.
get() {
  curl -fsSL --retry 3 -o "$6" "$2" || { rm -f "$6"; fail "$1: download failed"; }
  local got pub
  got=$(sha256_of "$6")
  if [ -n "$5" ]; then pub=$(curl -fsSL --retry 3 "$4" | grep -E "[ *]$5\$" | head -1 | cut -d' ' -f1)
  else pub=$(curl -fsSL --retry 3 "$4" | head -1 | cut -d' ' -f1); fi
  [ "$got" = "$3" ] && [ "$pub" = "$3" ] || { rm -f "$6"; fail "$1: CHECKSUM MISMATCH"; }
  echo "$1: sha256 ${3:0:16}... matches the pin and the published file"
}

GO_V=1.27.5 BUF_V=1.76.0 GRPCURL_V=1.9.4 KIND_V=v0.33.0 KUBECTL_V=v1.37.2
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported architecture" >&2; exit 2 ;; esac
case "$os-$arch" in
  linux-amd64)  BUF_P=Linux-x86_64  CURL_P=linux_x86_64 GO_SHA=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91 BUF_SHA=a5207dc47826c273d84ce310b803e802c44d5de7d00e999ab3f240905696a0b8 GRPCURL_SHA=97e13d58d2733a0e62cd2571d1d5f0c02823f0d25282f08bddedf1ad9c5d1736 KIND_SHA=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d KUBECTL_SHA=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4 ;;
  linux-arm64)  BUF_P=Linux-aarch64 CURL_P=linux_arm64  GO_SHA=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb BUF_SHA=fdb1d5ab6aedbc5b87974e6266ac45c34335fc68675682809871185d0df8ed49 GRPCURL_SHA=ad66227d90631da5428b4a5ccf28d63846f0f15649d8b2367df044a59edbb617 KIND_SHA=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2 KUBECTL_SHA=fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509 ;;
  darwin-arm64) BUF_P=Darwin-arm64  CURL_P=osx_arm64    GO_SHA=fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0 BUF_SHA=e911a56bc976944429e4435e754a7bcd2431354e797be622eeed891611f2664c GRPCURL_SHA=e0df111350acf8ee38f453f4e97e0474cfe1a987ee0c368ebe5383e6a4bccf25 KIND_SHA=0c8c7dbe5e23594a198b786c4bc13dacc101fa6196b0cb0b23a1ca44e61f4b4f KUBECTL_SHA=55701af0d51815ee335f240e48acf0959c3c23017ed3fa816e880c4a92bae581 ;;
  darwin-amd64) BUF_P=Darwin-x86_64 CURL_P=osx_x86_64   GO_SHA=830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597 BUF_SHA=53ebb24b13a1d9073c1b0880d4becf506409188d5a7292c1b093c5fc51e2c4a6 GRPCURL_SHA=0c1b24a82097862027af6abe88f362db73e4846859a3ceda2dd466e4dc971a06 KIND_SHA=5a99f26f57246dc9319dd294803313197a0f34d33c525b3ea8b655db5916ece0 KUBECTL_SHA=88379aff5c8111de6be0a394adffba2819e44cde269f3ab23cef76de1a48eaa8 ;;
  *) echo "no pinned downloads for $os-$arch" >&2; exit 2 ;;
esac

mkdir "$work/bin" "$work/dl"
export PATH="$work/bin:$PATH" GOTOOLCHAIN=local GOFLAGS=-mod=readonly

# ---- setup that every step needs ----
echo '## setup: the tools, each at a pinned release'
if [ "$(go env GOVERSION 2>/dev/null)" != "go$GO_V" ]; then
  f=go$GO_V.$os-$arch.tar.gz
  get "go $GO_V" "https://go.dev/dl/$f" "$GO_SHA" "https://dl.google.com/go/$f.sha256" "" "$work/dl/$f"
  tar -xzf "$work/dl/$f" -C "$work/dl" || fail "go archive"
  export PATH="$work/dl/go/bin:$PATH"
fi
rel=https://github.com/bufbuild/buf/releases/download/v$BUF_V
get "buf $BUF_V" "$rel/buf-$BUF_P" "$BUF_SHA" "$rel/sha256.txt" "buf-$BUF_P" "$work/bin/buf"
rel=https://github.com/fullstorydev/grpcurl/releases/download/v$GRPCURL_V
get "grpcurl $GRPCURL_V" "$rel/grpcurl_${GRPCURL_V}_$CURL_P.tar.gz" "$GRPCURL_SHA" "$rel/grpcurl_${GRPCURL_V}_checksums.txt" "grpcurl_${GRPCURL_V}_$CURL_P.tar.gz" "$work/dl/grpcurl.tgz"
tar -xzf "$work/dl/grpcurl.tgz" -C "$work/bin" grpcurl || fail "grpcurl archive"
chmod +x "$work/bin/buf"
run <<'CMD'
go version; buf --version; grpcurl -version
CMD

SRC="$work/src"
cp -R "$MODULE" "$SRC" || fail "copy of the module"
rm -rf "$SRC/certs"
cd "$SRC" || exit 1
BIN="$work/bin" C="$work/certs" LOG="$work/server.log"
go build -o "$BIN/" ./cmd/stockwatch ./cmd/stockctl ./cmd/labca || fail "the build"
labca "$C" || fail "labca"

ctl() { "$BIN/stockctl" -certs "$C" "$@"; }
# port_open PORT: something listens on it.
port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
wait_port() { local i; for i in $(seq 1 50); do port_open "$1" && return 0; sleep 0.2; done; return 1; }
for p in 7443 7444 7453 7454 7543 17443; do port_open $p && fail "port $p is in use"; done
stop_server() {
  [ -n "$SERVER" ] || return 0
  kill "$SERVER" 2>/dev/null
  local i
  for i in $(seq 1 75); do kill -0 "$SERVER" 2>/dev/null || break; sleep 0.2; done
  kill -9 "$SERVER" 2>/dev/null
  wait "$SERVER" 2>/dev/null
  SERVER=''
}
# serve FLAGS...: (re)start the server on 127.0.0.1:7443 with a fresh log file.
serve() {
  stop_server
  "$BIN/stockwatch" -certs "$C" -policy "$SRC/policy.json" "$@" >"$LOG" 2>&1 &
  SERVER=$!
  wait_port 7444 || { cat "$LOG"; fail "the server did not start"; }
}
# changed FILE FROM TO: replace text in a copy of a source file, and stop if the
# text is not there.
changed() {
  grep -qF -- "$2" "$1" || fail "$1 has no '$2'"
  FROM=$2 TO=$3 awk '{ i = index($0, ENVIRON["FROM"]); if (i) $0 = substr($0, 1, i-1) ENVIRON["TO"] substr($0, i+length(ENVIRON["FROM"])); print }' "$1" >"$1.new" && mv "$1.new" "$1"
}
PROTO=proto/bookstore/stockwatch/v1/stockwatch.proto

s1() {
  echo '## step 1: format, vet, staticcheck, the tests with the race detector and a short fuzz run'
  run <<'CMD'
gofmt -l . ; go vet ./... && echo "vet ok"
go tool staticcheck ./... && echo "staticcheck ok"
go test -race -count=1 ./... 2>&1 | tail -8
go test -count=1 -run '^$' -fuzz FuzzParseToken -fuzztime 10s . 2>&1 | tail -3
CMD
}

s2() {
  echo '## step 2: the contract. Lint it, and check that gen/ is what it produces'
  run <<'CMD'
buf lint && echo "lint ok"
./check-generated.sh
CMD
  echo 'Deliberate: edit the .proto and do not regenerate.'
  cp "$PROTO" "$work/proto.orig"
  changed "$PROTO" '  string book_id = 1;' $'  string book_id = 1;\n  string aisle = 8;'
  run <<'CMD'
./check-generated.sh 2>&1 | grep -E '^\+.*(Aisle|aisle)|out of date|matches' | head -4; echo "exit=${PIPESTATUS[0]}"
CMD
  cp "$work/proto.orig" "$PROTO"
  echo 'Deliberate: use a reserved number again.'
  changed "$PROTO" '  uint64 revision = 5;' $'  uint64 revision = 5;\n  int64 cost_cents = 4;'
  run <<'CMD'
buf build 2>&1 | head -3
CMD
  cp "$work/proto.orig" "$PROTO"
}

# variant NAME: a copy of the module for a changed server.
variant() { rm -rf "$work/$1"; cp -R "$SRC" "$work/$1"; }
# build_variant NAME: regenerate and build its server and client.
build_variant() {
  (cd "$work/$1" && buf generate && go build -o "$work/bin-$1/" ./cmd/stockwatch ./cmd/stockctl) || fail "build of $1"
}
# with_server_of NAME: run the changed server in place of the released one.
with_server_of() {
  stop_server
  "$work/bin-$1/stockwatch" -certs "$C" -policy "$SRC/policy.json" -feed 0 >"$LOG" 2>&1 &
  SERVER=$!
  wait_port 7444 || { cat "$LOG"; fail "the server of $1 did not start"; }
}

s3() {
  echo '## step 3: a safe change. The new server fills a new field; the client is the old binary'
  variant safe
  changed "$work/safe/$PROTO" '  google.protobuf.Timestamp changed_at = 6;' $'  google.protobuf.Timestamp changed_at = 6;\n  string warehouse = 7;'
  changed "$work/safe/server.go" 'BookId:    c.Book,' 'BookId: c.Book, Warehouse: "north",'
  build_variant safe
  with_server_of safe
  run <<'CMD'
ctl get book-001
grpcurl -cacert "$C/ca.crt" -cert "$C/storefront.crt" -key "$C/storefront.key" -import-path "$work/safe/proto" -proto bookstore/stockwatch/v1/stockwatch.proto -d '{"book_id":"book-001"}' 127.0.0.1:7443 bookstore.stockwatch.v1.StockWatch/GetStock
CMD
  stop_server
}

s4() {
  echo '## step 4: deliberate: quantity moves to number 7 and number 2 becomes reorder_level'
  echo 'Predict what the old client prints for a book with 21 copies.'
  variant reuse
  changed "$work/reuse/$PROTO" 'optional int32 quantity = 2;' $'optional int32 reorder_level = 2;\n  optional int32 quantity = 7;'
  # The server code still compiles: it sets Quantity as before, and now also
  # the reorder level.
  changed "$work/reuse/server.go" 'BookId:    c.Book,' 'BookId: c.Book, ReorderLevel: new(int32(LowStock)),'
  build_variant reuse
  run <<'CMD'
diff <(grep -E 'quantity =|reorder_level =' "$PROTO") <(grep -E 'quantity =|reorder_level =' "$work/reuse/$PROTO")
CMD
  serve -feed 0
  echo 'Against the old server:'
  run <<'CMD'
ctl get book-001; ctl get book-002; ctl get book-005
CMD
  with_server_of reuse
  echo 'Against the changed server, the same client binary:'
  run <<'CMD'
ctl get book-001; echo "exit=$?"; ctl get book-002; ctl get book-005
CMD
  echo 'A client built from the new contract:'
  run <<'CMD'
"$work/bin-reuse/stockctl" -certs "$C" get book-001
CMD
  stop_server
}

s5() {
  echo '## step 5: buf breaking against the contract as released. Predict which category misses the reuse'
  buf build -o "$work/released.binpb" || fail "buf build"
  local v
  for v in safe reuse move; do
    rm -rf "$work/br-$v"; mkdir "$work/br-$v"; cp -R proto buf.yaml "$work/br-$v/"
  done
  changed "$work/br-safe/$PROTO" '  google.protobuf.Timestamp changed_at = 6;' $'  google.protobuf.Timestamp changed_at = 6;\n  string warehouse = 7;'
  changed "$work/br-reuse/$PROTO" 'optional int32 quantity = 2;' $'optional int32 reorder_level = 2;\n  optional int32 quantity = 7;'
  # A change to the source only: the enum moves to a second file of the same
  # package. No number, name or type changes.
  local f="$work/br-move/$PROTO" to="$work/br-move/${PROTO%/*}/availability.proto"
  { grep -E '^(syntax|package|option go_package)' "$f"; sed -n '/^enum Availability {$/,/^}$/p' "$f"; } >"$to"
  grep -q '^enum Availability {$' "$to" || fail "the enum was not copied"
  sed '/^enum Availability {$/,/^}$/d' "$f" >"$f.new" && mv "$f.new" "$f"
  changed "$f" 'import "google/protobuf/timestamp.proto";' $'import "bookstore/stockwatch/v1/availability.proto";\nimport "google/protobuf/timestamp.proto";'
  breaking() { # breaking CHANGE CATEGORY
    (cd "$work/br-$1" && buf breaking --against "$work/released.binpb" \
      --config "{\"version\":\"v2\",\"modules\":[{\"path\":\"proto\"}],\"breaking\":{\"use\":[\"$2\"]}}" 2>&1 | sed "s#^proto/bookstore/stockwatch/v1/##"; exit "${PIPESTATUS[0]}")
  }
  echo 'With the module buf.yaml, which uses FILE:'
  run <<'CMD'
(cd "$work/br-safe" && buf breaking --against "$work/released.binpb"); echo "new field: exit=$?"
(cd "$work/br-reuse" && buf breaking --against "$work/released.binpb"); echo "reused number: exit=$?"
CMD
  run <<'CMD'
for category in WIRE WIRE_JSON; do breaking reuse $category; echo "reused number, $category: exit=$?"; done
for category in WIRE WIRE_JSON FILE; do breaking move $category; echo "enum moved to another file, $category: exit=$?"; done
CMD
}

s6() {
  echo '## step 6: deliberate: TLS that verifies the server only'
  serve -feed 0 -client-auth none
  run <<'CMD'
ctl -as "" get book-001
grpcurl -cacert "$C/ca.crt" -import-path proto -proto bookstore/stockwatch/v1/stockwatch.proto -d '{"book_id":"book-002"}' 127.0.0.1:7443 bookstore.stockwatch.v1.StockWatch/GetStock
CMD
  stop_server
}

# cert_of NAME: the parts of a certificate that matter here.
cert_of() { openssl x509 -in "$C/$1.crt" -noout -text | grep -E -A1 'Subject:|Subject Alternative Name' | grep -E 'Subject:|URI:|DNS:' | sed 's/^ */  /'; }
refusals() { grep -c 'refused a handshake' "$LOG"; }
last_refusal() { grep 'refused a handshake' "$LOG" | tail -1 | sed -E 's/127\.0\.0\.1:[0-9]+/127.0.0.1:PORT/g'; }

s7() {
  echo '## step 7: RequireAndVerifyClientCert, identity from the URI SAN, deny by default'
  serve -feed 0
  run <<'CMD'
for name in storefront reports common-name-only; do echo "$name:"; cert_of $name; done
cat policy.json
ctl -as storefront get book-005
ctl -as reports get book-001
CMD
  echo 'Refusal 1, deliberate: no certificate.'
  run <<'CMD'
ctl -as "" get book-001
last_refusal
CMD
  echo 'Refusal 2, deliberate: the right names, signed by another CA.'
  run <<'CMD'
ctl -as other-ca-client get book-001
last_refusal
CMD
  echo 'Refusal 3, deliberate: an expired certificate.'
  run <<'CMD'
ctl -as expired get book-001
last_refusal
CMD
  echo 'Refusal 4, deliberate: a valid certificate without the permission.'
  run <<'CMD'
ctl -as reports get book-005
ctl -as reports -for 2s watch book-001
ctl -as common-name-only get book-001
CMD
  echo 'Refusal 5, deliberate: the server presents a certificate for another name.'
  serve -feed 0 -cert-name server-wrong-name
  run <<'CMD'
cert_of server-wrong-name
ctl -server-name stockwatch get book-001
CMD
  stop_server
}

s8() {
  echo '## step 8: reflection is off unless -reflection is set'
  serve -feed 0
  TLSFLAGS="-cacert $C/ca.crt -cert $C/storefront.crt -key $C/storefront.key"
  run <<'CMD'
grpcurl $TLSFLAGS 127.0.0.1:7443 list
CMD
  echo 'With -reflection the policy still applies: the reflection method is not in it.'
  serve -feed 0 -reflection
  run <<'CMD'
grpcurl $TLSFLAGS 127.0.0.1:7443 list
CMD
  stop_server
}

served_serial() {
  openssl s_client -connect "127.0.0.1:${1:-7443}" -alpn h2 -cert "$C/storefront.crt" -key "$C/storefront.key" </dev/null 2>/dev/null |
    openssl x509 -noout -serial 2>/dev/null | cut -c1-23
}
# put FILE DEST: replace a certificate file in one step.
put() { cp "$1" "$2.tmp" && mv "$2.tmp" "$2"; }

s9() {
  echo '## step 9: renew the server certificate, then replace the CA of the clients, without a restart'
  rm -rf "$work/next"; labca "$work/next" || fail "labca"
  cp -R "$C" "$work/saved"
  serve -feed 0
  run <<'CMD'
served_serial; echo "server pid $SERVER"
put "$C/server-next.key" "$C/server.key"; put "$C/server-next.crt" "$C/server.crt"; sleep 3
served_serial; kill -0 $SERVER && echo "server pid $SERVER, not restarted"
ctl get book-001
CMD
  echo 'A new CA for the clients. Deliberate: a certificate from it is refused until the server trusts it.'
  put "$work/next/storefront.crt" "$C/storefront-next.crt"; put "$work/next/storefront.key" "$C/storefront-next.key"
  run <<'CMD'
ctl -as storefront-next get book-001
cat "$C/ca.crt" "$work/next/ca.crt" > "$work/both.crt"; put "$C/ca.crt" "$C/old-ca.crt"; put "$work/both.crt" "$C/ca.crt"; sleep 3
ctl -as storefront-next get book-001
ctl -as storefront get book-001
CMD
  run <<'CMD'
put "$work/next/ca.crt" "$C/ca.crt"; sleep 3
ctl -as storefront -ca old-ca get book-001
ctl -as storefront-next -ca old-ca get book-001
CMD
  stop_server
  rm -rf "$C" && mv "$work/saved" "$C"
}

s10() {
  echo '## step 10: a certificate that expires while its stream is open. Deliberate: no maximum stream age'
  local saved=$C
  C="$work/short1"; labca -short 15s "$C" || fail "labca"
  serve -feed 1 -max-stream-age 0
  echo 'Predict: the certificate lives 15 s and the client watches for 25 s. When does the stream end?'
  run <<'CMD'
openssl x509 -in "$C/shortlived.crt" -noout -enddate; date -u '+now       %b %e %H:%M:%S %Y GMT'
ctl -as shortlived -for 25s -summary watch
date -u '+now       %b %e %H:%M:%S %Y GMT'
ctl -as shortlived get book-001
CMD
  C="$work/short2"; labca -short 15s "$C" || fail "labca"
  echo 'With a maximum stream age of one minute, cut short by the end of the certificate:'
  serve -feed 1 -max-stream-age 1m
  run <<'CMD'
ctl -as shortlived -for 40s -summary watch
CMD
  echo 'And for a certificate that stays valid, the age alone. -max-stream-age 5s:'
  serve -feed 1 -max-stream-age 5s
  run <<'CMD'
ctl -as storefront -for 40s -summary watch
CMD
  stop_server
  C=$saved
}

slow_reader() { # slow_reader POLICY
  serve -slow "$1" -books 100 -feed 5000 -queue 2000 -history 1000 -max-stream-age 0 -stats 2s
  ctl -for 12s -summary watch >"$work/healthy.out" 2>&1 &
  local healthy=$!
  sleep 2
  ctl -for 24s -stall 16s -summary watch >"$work/stalled.out" 2>&1 &
  local stalled=$!
  sleep 4
  run <<'CMD'
ctl -timeout 2s get book-001
CMD
  wait $healthy
  echo "the healthy reader, which watched for 12 s:"
  sed 's/; last token.*//' "$work/healthy.out"
  echo "the reader that stopped for 16 s:"
  wait $stalled
  grep -vE '^book-' "$work/stalled.out" | sed -E 's/last token .*/last token .../; s/resume_token:[A-Za-z0-9_-]+/resume_token:.../'
  echo "the server, every 2 s:"
  grep '^stats' "$LOG" | head -11
  echo
  stop_server
}

s11() {
  echo '## step 11: one reader stops reading. 100 books, 5000 changes a second'
  echo 'Deliberate, -slow lockstep: the publisher sends to each subscriber under one lock. Predict what the healthy reader sees.'
  slow_reader lockstep
  echo 'Deliberate, -slow unbounded: a queue for each subscriber with no limit.'
  slow_reader unbounded
  echo '-slow latest: at most one waiting change for each book.'
  slow_reader latest
  echo '-slow end: at most 2000 waiting changes, then the stream ends.'
  slow_reader end
}

s12() {
  echo '## step 12: SIGTERM with a watch open. Deliberate: GracefulStop alone'
  serve -feed 2 -drain=false -stop-timeout 0
  ctl -for 15s -summary watch >"$work/watch.out" 2>&1 &
  local w=$!
  sleep 2
  echo 'Predict: how long after SIGTERM does the server exit?'
  run <<'CMD'
kill -TERM $SERVER; sleep 5
kill -0 $SERVER && echo "still running 5 s after SIGTERM"
CMD
  wait $w
  sed 's/; last token.*//' "$work/watch.out"
  wait $SERVER; SERVER=''
  run <<'CMD'
grep -E 'shutting down|stopped' "$LOG"
CMD
  echo 'With -drain, the default: streams are told to end first.'
  serve -feed 2
  ctl -for 15s -summary watch >"$work/watch.out" 2>&1 &
  w=$!
  sleep 2
  run <<'CMD'
kill -TERM $SERVER; wait $SERVER; echo "exit=$?"
grep -E 'shutting down|stopped' "$LOG"
CMD
  SERVER=''
  wait $w
  sed 's/; last token.*//' "$work/watch.out"
}

s13() {
  echo '## step 13: a client that pings every 10 s on a quiet stream'
  echo 'Deliberate: the server keeps gRPC default enforcement, one ping in 5 minutes.'
  serve -feed 0 -max-stream-age 0
  "$BIN/stockwatch" -certs "$C" -policy "$SRC/policy.json" -feed 0 -max-stream-age 0 -ping-min-time 5s \
    -listen 127.0.0.1:7453 -health 127.0.0.1:7454 >"$work/server2.log" 2>&1 &
  SERVER2=$!
  wait_port 7454 || fail "the second server did not start"
  ctl -for 60s -ping 10s -summary watch >"$work/ping.out" 2>&1 &
  local a=$!
  ctl -addr 127.0.0.1:7453 -for 60s -ping 10s -summary watch >"$work/ping2.out" 2>&1 &
  local b=$!
  echo 'Predict: does the stream survive 60 s?'
  wait $a $b
  echo "-ping-min-time 5m:"
  sed 's/; last token.*//' "$work/ping.out"
  echo "-ping-min-time 5s:"
  sed 's/; last token.*//' "$work/ping2.out"
  kill $SERVER2; wait $SERVER2 2>/dev/null; SERVER2=''
  stop_server
}

s14() {
  echo '## step 14: resume. The server keeps a change log, restarts, and the client passes its token'
  rm -f "$work/changes"
  serve -feed 2 -log "$work/changes"
  run <<'CMD'
ctl -for 2s -tokens watch book-001 book-002 book-003 | tee "$work/first.out"
TOKEN=$(sed -n 's/.*last token //p' "$work/first.out")
CMD
  serve -feed 2 -log "$work/changes"
  sleep 3
  run <<'CMD'
ctl -resume "$TOKEN" -for 1s watch book-001 book-002 book-003
CMD
  echo 'Deliberate: the same token against a server whose log is new, once its feed has passed the token.'
  serve -feed 50 -stats 500ms
  sleep 2
  run <<'CMD'
grep '^stats' "$LOG" | tail -1
ctl -resume "$TOKEN" -for 1s watch book-001
ctl -resume garbage -for 1s watch book-001
CMD
  stop_server
}

s15() {
  echo '## step 15: the rebuild check. The starting point reconnects without its token, so it fails'
  run <<'CMD'
rebuild/check.sh rebuild/starter 2>&1 | sed -E 's/had printed [0-9]+ lines/had printed N lines/'; echo "exit=${PIPESTATUS[0]}"
CMD
  mkdir -p "$work/answer"
  base64 --decode <rebuild/answer/main.go.b64 >"$work/answer/main.go" || fail "decode"
  echo 'The sealed answer:'
  run <<'CMD'
rebuild/check.sh "$work/answer" 2>&1 | sed -E 's/had printed [0-9]+ lines/had printed N lines/'; echo "exit=${PIPESTATUS[0]}"
CMD
  rm -rf "$work/answer"
}

s16() {
  echo '## step 16: on Kubernetes: restricted namespace, certificates from a Secret, renewed under a running Pod'
  docker ps -a --format '{{.Names}}' | grep -q "^$CC-control-plane\$" && fail "a kind cluster named $CC already exists"
  get "kind $KIND_V" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch" "$KIND_SHA" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_V/kind-$os-$arch.sha256sum" "" "$work/bin/kind"
  get "kubectl $KUBECTL_V" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl" "$KUBECTL_SHA" "https://dl.k8s.io/release/$KUBECTL_V/bin/$os/$arch/kubectl.sha256" "" "$work/bin/kubectl"
  chmod +x "$work/bin/kind" "$work/bin/kubectl"
  export KUBECONFIG="$work/kubeconfig"

  # The restricted-default config of chapter 00.07, renamed, with etcd fsync off.
  sed -e "s/^name: .*/name: $CC/" -e 's/^        kind: ClusterConfiguration$/&\
        etcd:\
          local:\
            extraArgs:\
              - name: unsafe-no-fsync\
                value: "true"/' "$KINDCFG" >"$work/kind.yaml"
  grep -q unsafe-no-fsync "$work/kind.yaml" || fail "the kind config was not changed"
  made=1
  (cd "$REPO/full-guide" && kind create cluster --name "$CC" --config "$work/kind.yaml" --wait 180s) >"$work/kind.log" 2>&1 || { tail -30 "$work/kind.log"; fail "kind create"; }
  case "$(kubectl config current-context)" in kind-*) ;; *) fail "the context is not a kind cluster" ;; esac
  built=1
  docker build -q -t "$IMG" "$SRC" >"$work/build.log" 2>&1 || { tail -30 "$work/build.log"; fail "docker build"; }
  kind load docker-image "$IMG" --name "$CC" >/dev/null 2>&1 || fail "kind load"

  cat >"$work/app.yaml" <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: stockwatch, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: storefront, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny, namespace: $NS}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: storefront-to-stockwatch, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: stockwatch}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {app: storefront}}}]
      ports: [{port: 7443}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: storefront-egress, namespace: $NS}
spec:
  podSelector: {matchLabels: {app: storefront}}
  policyTypes: [Egress]
  egress:
    - to: [{podSelector: {matchLabels: {app: stockwatch}}}]
      ports: [{port: 7443}]
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{port: 53, protocol: UDP}, {port: 53, protocol: TCP}]
---
apiVersion: v1
kind: Service
metadata: {name: stockwatch, namespace: $NS}
spec:
  selector: {app: stockwatch}
  ports: [{name: grpc, port: 7443}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: stockwatch, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: stockwatch}}
  template:
    metadata: {labels: {app: stockwatch}}
    spec:
      serviceAccountName: stockwatch
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: stockwatch
          image: $IMG
          imagePullPolicy: Never
          args: [-listen=0.0.0.0:7443, -health=0.0.0.0:7444, -certs=/certs, -policy=/etc/stockwatch/policy.json, -max-stream-age=10m]
          ports: [{containerPort: 7443}, {containerPort: 7444}]
          readinessProbe: {grpc: {port: 7444}}
          livenessProbe: {grpc: {port: 7444}, periodSeconds: 20}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 50m, memory: 32Mi}
            limits: {memory: 128Mi}
          volumeMounts:
            - {name: certs, mountPath: /certs, readOnly: true}
            - {name: policy, mountPath: /etc/stockwatch, readOnly: true}
      volumes:
        - name: certs
          secret: {secretName: stockwatch-tls, defaultMode: 0440}
        - name: policy
          configMap: {name: stockwatch-policy}
YAML
  # The watcher is applied once the server is ready: it does not reconnect.
  cat >"$work/watcher.yaml" <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: storefront, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: storefront}}
  template:
    metadata: {labels: {app: storefront}}
    spec:
      serviceAccountName: storefront
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: watcher
          image: $IMG
          imagePullPolicy: Never
          command: [/usr/local/bin/stockctl]
          args: [-addr=stockwatch:7443, -certs=/certs, -for=1h, watch]
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          resources:
            requests: {cpu: 20m, memory: 16Mi}
            limits: {memory: 64Mi}
          volumeMounts:
            - {name: certs, mountPath: /certs, readOnly: true}
      volumes:
        - name: certs
          secret: {secretName: storefront-tls, defaultMode: 0440}
YAML
  secret() { # secret NAME FILE...
    local name=$1; shift
    local args=() f
    for f in "$@"; do args+=("--from-file=${f%%=*}=$C/${f#*=}"); done
    kubectl -n "$NS" create secret generic "$name" "${args[@]}" --dry-run=client -o yaml | kubectl apply -f -
  }
  kubectl apply -f <(sed -n '1,/^---$/p' "$work/app.yaml" | sed '$d') >/dev/null
  run <<'CMD'
secret stockwatch-tls server.crt=server.crt server.key=server.key ca.crt=ca.crt
secret storefront-tls storefront.crt=storefront.crt storefront.key=storefront.key ca.crt=ca.crt
kubectl -n $NS create configmap stockwatch-policy --from-file=policy.json
kubectl apply -f "$work/app.yaml"
kubectl -n $NS rollout status deploy/stockwatch --timeout=120s
kubectl apply -f "$work/watcher.yaml"
kubectl -n $NS rollout status deploy/storefront --timeout=120s
sleep 8; kubectl -n $NS logs deploy/storefront --tail=3
CMD
  kubectl -n "$NS" port-forward deploy/stockwatch 17443:7443 >"$work/pf.log" 2>&1 &
  PF=$!
  wait_port 17443 || fail "port-forward"
  echo 'Predict: the Secret changes now. How long until the server presents the new certificate?'
  run <<'CMD'
OLD=$(served_serial 17443); echo "$OLD"
secret stockwatch-tls server.crt=server-next.crt server.key=server-next.key ca.crt=ca.crt
T=$SECONDS; while [ "$(served_serial 17443)" = "$OLD" ] && [ $((SECONDS-T)) -lt 240 ]; do sleep 3; done
served_serial 17443; echo "served after $((SECONDS-T)) s"
kubectl -n $NS get pods -o custom-columns=NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount
kubectl -n $NS logs deploy/storefront --since=5s | tail -2
CMD
  kill "$PF" 2>/dev/null; wait "$PF" 2>/dev/null; PF=''
}

for n in $STEPS; do "s$n"; done

echo '## footprint'
if [ "$made" = 1 ]; then
  run <<'CMD'
docker stats --no-stream --format '{{.Name}} memory {{.MemUsage}}' $CC-control-plane
CMD
fi
if [ -r /proc/pressure/memory ]; then
  run <<'CMD'
cat /proc/pressure/memory
free -m | head -2
CMD
fi
stop_server
