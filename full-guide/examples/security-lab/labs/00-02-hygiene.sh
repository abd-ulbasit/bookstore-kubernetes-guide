#!/usr/bin/env bash
# Lab 00.02, image hygiene: what the chapter's build and checks do not show.
# Tier A, run with cluster=none.
#
# What it shows. Six checks on image builds, each with a control:
#   2a, 2b  a secret file sits in the build context and COPY . . puts it in
#           the image; a .dockerignore keeps it out
#   2c, 2d  COPY against ADD: ADD extracts a local tar, fetches a URL and does
#           not extract it, and refuses bytes that miss a --checksum
#   3a, 3b  a file deleted in a later layer is still in the earlier layer and
#           can be read back from docker save; a BuildKit secret mount leaves
#           nothing in any layer
#   3d      the same service built two ways, a naive single stage image and
#           the chapter's hardened one: size, layers, lint, scanner findings,
#           user and the tools an attacker would find
#   3e      glibc against musl: a glibc binary does not start on Alpine, and
#           the catalog binary needs no libc at all
#   3f      the base image policy as a check: every FROM pinned by digest, and
#           whether each pinned tag still points at the pinned digest
# Step 1a downloads Trivy, checks it and pulls the images by digest. Step 7a
# removes what the lab made.
#
# This lab uses no cluster. It never calls kubectl, so there is no kind
# context to check and no p00-02-* namespace to create. Where the chapter's
# baseline would apply to a Pod, the containers here run with its Docker
# counterparts: a numeric non-root user, --read-only, --cap-drop=ALL and
# --security-opt=no-new-privileges. The one run with no --user shows a default.
#
# What it creates: a temporary directory with throwaway build contexts and
# Dockerfiles, images tagged p00-02-hyg/<name>:dev, containers named
# p00-02-hyg-*, and a Python HTTP server on 127.0.0.1 that serves one file.
# On exit the lab removes the temporary directory, the p00-02-hyg-*
# containers, the p00-02-hyg/* images and the Python server. It does not
# remove the images it pulled by digest (busybox, alpine, debian, golang,
# hadolint, and the golang-alpine and distroless catalog base images), and it
# does not prune the BuildKit cache, so both stay on the engine; remove them
# yourself with docker image rm and docker builder prune if you want the space
# back. Run it on Linux with a local Docker engine: step 2d
# has the engine fetch from 127.0.0.1, which a remote engine or a desktop VM
# cannot reach. Downloads: Trivy 0.76.1 from its GitHub release, checked
# against the SHA-256 the release publishes, and base images pinned by digest.
# Nothing reaches a cloud account, and nothing is written in the repository.
# Every secret in it is a random string made for the run, and not a
# credential.
#
# Needs docker with buildx, curl, tar, jq, openssl, git, file and python3.
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; LAST_RC=$?; echo; }
# A check the lab itself makes, so a wrong result turns into a non-zero exit.
FAIL=0
ok() { if eval "$2"; then echo "check passed: $1"; else echo "CHECK FAILED: $1"; FAIL=1; fi; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CATALOG="$REPO/full-guide/examples/bookstore/app/catalog"
[ -f "$CATALOG/Dockerfile" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
command -v docker >/dev/null 2>&1 || { echo "docker is required" >&2; exit 2; }

work=$(mktemp -d) && cd "$work" || exit 1
tools=$work/tools
mkdir -p "$tools/bin" df
cp -R "$CATALOG" catalog
SRV_PID=
cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  docker rm -f p00-02-hyg-cp >/dev/null 2>&1
  docker image ls -q --filter 'reference=p00-02-hyg/*' | sort -u | xargs -r docker image rm -f >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

export PATH="$tools/bin:$PATH"
export TRIVY_CACHE_DIR=$work/trivy-cache TRIVY_DISABLE_VEX_NOTICE=true

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    trivyarch=Linux-64bit
    TRIVY_SHA=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  Linux-aarch64 | Linux-arm64)
    trivyarch=Linux-ARM64
    TRIVY_SHA=e174dff2a6dba5e3ae41f8d0537a6324405bd08132497340304c6b20e0f16a1f ;;
  *) echo "unsupported platform: $(uname -s)-$(uname -m)" >&2; exit 2 ;;
esac

# Step 3e reads the ELF header with file(1). Where it is missing, readelf says
# the same two things the step needs: static or dynamic, and the interpreter.
command -v file >/dev/null 2>&1 || file() { # -b PATH
  readelf -l "$2" 2>/dev/null | awk '/Requesting program interpreter/ {sub(/.*interpreter: /, ""); sub(/\]$/, ""); print "dynamically linked, interpreter " $0; f = 1} END {if (!f) print "statically linked"}'
}

sha256_of() { sha256sum "$1" | cut -d' ' -f1; }

# Download URL to OUT and compare its sha256 with the value the project
# publishes. A mismatch stops the step.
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


echo '## step 1a: Trivy 0.76.1 at its pinned release, against the published checksum'
run <<'CMD'
fetch_verified "https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_$trivyarch.tar.gz" "$TRIVY_SHA" "$tools/trivy.tgz" && tar -xzf "$tools/trivy.tgz" -C "$tools/bin" trivy && trivy --version | head -1
CMD
{ [ "$LAST_RC" = 0 ] && command -v trivy >/dev/null; } || { echo "tool setup failed: trivy" >&2; exit 2; }
run <<'CMD'
curl -fsSL "https://github.com/aquasecurity/trivy/releases/download/v0.76.1/trivy_0.76.1_checksums.txt" | grep -F "$TRIVY_SHA  trivy_0.76.1_$trivyarch.tar.gz" | wc -l
CMD
run <<'CMD'
docker version --format '{{.Server.Version}} {{.Server.Os}}/{{.Server.Arch}}'; docker buildx version | cut -d' ' -f1-3
CMD
# Pull every image the lab names, by digest, so a pull's progress lines stay
# out of the steps below.
run <<'CMD'
for ref in \
  busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662 \
  alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2 \
  debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 \
  golang@sha256:2c0eaf6743e8e92dbd002be17345b4abe0579a4c76cb393d2bd7cf1c6d23f8bb \
  ghcr.io/hadolint/hadolint@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d; do
  docker pull -q "$ref" | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]+/@sha256:\1.../'
done
CMD

echo '## step 2a: a secret file in the build context, and COPY . . with no .dockerignore'
run <<'CMD'
cp -R catalog leak
printf 'DB_PASSWORD=lab-%s\n' "$(openssl rand -hex 8)" > leak/.env
git -C leak init -q && git -C leak add -A
cat > df/leak <<'EOF'
# busybox:1.36, pinned by digest
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
WORKDIR /app
COPY . .
EOF
ls -A leak
CMD
run <<'CMD'
docker build --progress=plain -f df/leak -t p00-02-hyg/leak:dev leak 2>&1 | grep -E 'transferring context: [0-9]'
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/leak:dev sh -c 'ls -A /app; cat /app/.env'
CMD
run <<'CMD'
docker history --no-trunc --format '{{.CreatedBy}}' p00-02-hyg/leak:dev | grep -c -i -E 'secret|token|password|api.?key'
CMD
ok "the secret is in the image, and the chapter's history grep does not see it" "docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/leak:dev cat /app/.env | grep -q '^DB_PASSWORD=lab-'"
echo

echo '## step 2b: the same context with a .dockerignore'
# A copy with its own name: BuildKit sends only what changed since the last
# transfer of a directory, so the size would not be comparable.
run <<'CMD'
cp -R leak clean
printf '.env\n.git\n' > clean/.dockerignore
cat clean/.dockerignore
CMD
run <<'CMD'
docker build --progress=plain -f df/leak -t p00-02-hyg/clean:dev clean 2>&1 | grep -E 'transferring context: [0-9]'
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/clean:dev sh -c 'ls -A /app; cat /app/.env; echo "exit=$?"'
CMD
ok "the .dockerignore keeps .env out of the image" "! docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/clean:dev test -e /app/.env"
echo

echo '## step 2c: COPY keeps a tar as it is, ADD extracts a local tar'
run <<'CMD'
mkdir -p payload ctx-add
printf 'hello from the archive\n' > payload/hello.txt
tar -cf ctx-add/app.tar -C payload .
cat > df/add <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
COPY app.tar /copy/app.tar
ADD app.tar /add/
EOF
docker build -q -f df/add -t p00-02-hyg/add:dev ctx-add > /dev/null && echo built
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/add:dev find /copy /add
CMD
ok "COPY left the tar whole and ADD extracted it" "docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/add:dev sh -c 'test -f /copy/app.tar && test -f /add/hello.txt'"
echo

echo '## step 2d: ADD from a URL is not extracted, and --checksum pins the bytes'
PORT=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
run <<'CMD'
mkdir -p srv
cp ctx-add/app.tar srv/payload.tar
python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory srv > srv.log 2>&1 &
SRV_PID=$!
sleep 2
V1=$(sha256_of srv/payload.tar); echo "served file, first version: sha256:$V1"
cat > df/url <<EOF
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
ADD http://127.0.0.1:$PORT/payload.tar /url/payload.tar
EOF
tail -n 1 df/url | sed "s/:$PORT/:PORT/"
docker build -q -f df/url -t p00-02-hyg/url:dev ctx-add > /dev/null && echo built
CMD
{ [ -n "$SRV_PID" ] && kill -0 "$SRV_PID" 2>/dev/null; } || { echo "the local server did not start" >&2; FAIL=1; }
run <<'CMD'
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/url:dev sh -c 'find /url; ls -ln /url/payload.tar; sha256sum /url/payload.tar'
CMD
run <<'CMD'
printf 'changed on the server\n' > payload/hello.txt
tar -cf srv/payload.tar -C payload .
V2=$(sha256_of srv/payload.tar); echo "served file, second version: sha256:$V2"
docker build -q --no-cache -f df/url -t p00-02-hyg/url:dev ctx-add > /dev/null && echo "rebuilt from the same Dockerfile"
CMD
run <<'CMD'
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/url:dev sha256sum /url/payload.tar
CMD
ok "the same Dockerfile fetched different bytes" "[ \"\$(docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/url:dev sha256sum /url/payload.tar | cut -d' ' -f1)\" = \"\$V2\" ] && [ \"\$V1\" != \"\$V2\" ]"
echo
run <<'CMD'
cat > df/url-pinned <<EOF
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
ADD --checksum=sha256:$V1 http://127.0.0.1:$PORT/payload.tar /url/payload.tar
EOF
docker build --progress=plain -f df/url-pinned -t p00-02-hyg/url-pinned:dev ctx-add 2>&1 | grep -i -E 'checksum|ERROR' | sed -e "s/:$PORT/:PORT/g" -e "s/$V1/<first version>/g" -e "s/$V2/<second version>/g" | head -n 3
echo "exit=${PIPESTATUS[0]}"
CMD
ok "a --checksum that no longer matches stops the build" "! docker build -q -f df/url-pinned -t p00-02-hyg/url-pinned:dev ctx-add > /dev/null 2>&1"
echo
run <<'CMD'
sed -i "s/--checksum=sha256:$V1/--checksum=sha256:$V2/" df/url-pinned
docker build -q -f df/url-pinned -t p00-02-hyg/url-pinned:dev ctx-add > /dev/null && echo "built with a matching --checksum"
CMD
kill "$SRV_PID" 2>/dev/null; SRV_PID=

echo '## step 3a: a file deleted in a later layer is still in the image'
run <<'CMD'
mkdir -p del
printf 'DB_PASSWORD=lab-%s\n' "$(openssl rand -hex 8)" > del/deploy.env
cat > df/del <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
COPY deploy.env /opt/deploy.env
RUN rm /opt/deploy.env
EOF
docker build -q -f df/del -t p00-02-hyg/del:dev del > /dev/null && echo built
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/del:dev ls -A /opt; echo "exit=$?"
CMD
run <<'CMD'
docker history --no-trunc --format '{{.CreatedBy}}' p00-02-hyg/del:dev | head -n 2
CMD
run <<'CMD'
mkdir saved-del && docker save p00-02-hyg/del:dev | tar -x -C saved-del
n=0; for l in $(jq -r '.[0].Layers[]' saved-del/manifest.json); do n=$((n+1)); echo "layer $n: $(tar -tf "saved-del/$l" | grep 'deploy.env' | tr '\n' ' ')"; done
CMD
run <<'CMD'
for l in $(jq -r '.[0].Layers[]' saved-del/manifest.json); do tar -tf "saved-del/$l" | grep -q '^opt/deploy.env$' && tar -xOf "saved-del/$l" opt/deploy.env > recovered.env; done
cat recovered.env
cmp recovered.env del/deploy.env && echo "identical to the file the build deleted"
CMD
ok "the deleted file was read back from a layer" "cmp -s recovered.env del/deploy.env"
echo

echo '## step 3b: a BuildKit secret mount leaves nothing in any layer'
run <<'CMD'
printf 'lab-%s\n' "$(openssl rand -hex 8)" > dbpass.txt
cat > df/mount <<'EOF'
FROM busybox@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662
RUN --mount=type=secret,id=dbpass wc -c < /run/secrets/dbpass > /bytes.txt
EOF
docker build -q -f df/mount --secret id=dbpass,src=dbpass.txt -t p00-02-hyg/mount:dev del > /dev/null && echo built
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/mount:dev cat /bytes.txt
CMD
run <<'CMD'
layer_hits() { # saved-dir needle: how many lines of each layer hold the needle
  local n=0 l
  for l in $(jq -r '.[0].Layers[]' "$1/manifest.json"); do
    n=$((n+1)); echo "layer $n: $(tar -xOf "$1/$l" 2>/dev/null | grep -a -c -F -- "$2") line(s)"
  done
}
mkdir saved-mount && docker save p00-02-hyg/mount:dev | tar -x -C saved-mount
echo "control, the image with the deleted file:"; layer_hits saved-del "$(cat del/deploy.env)"
echo "the secret mount image:"; layer_hits saved-mount "$(cat dbpass.txt)"
CMD
ok "the search finds the deleted file's text and finds nothing for the mounted secret" "[ \"\$(layer_hits saved-del \"\$(cat del/deploy.env)\" | grep -c -v ' 0 line')\" = 1 ] && [ \"\$(layer_hits saved-mount \"\$(cat dbpass.txt)\" | grep -c -v ' 0 line')\" = 0 ]"
echo

echo '## step 3d: a naive single stage image against the hardened catalog image'
run <<'CMD'
cat > df/naive <<'EOF'
# golang:1.26.12, pinned by digest here so the measurement repeats
FROM golang@sha256:2c0eaf6743e8e92dbd002be17345b4abe0579a4c76cb393d2bd7cf1c6d23f8bb
WORKDIR /src
COPY . .
RUN go build -o /catalog .
EXPOSE 8080
CMD ["/catalog"]
EOF
docker build -q -f df/naive -t p00-02-hyg/naive:dev catalog > /dev/null && echo "naive built"
docker build -q -t p00-02-hyg/catalog:dev catalog > /dev/null && echo "hardened built"
CMD
run <<'CMD'
docker image ls --filter 'reference=p00-02-hyg/naive' --filter 'reference=p00-02-hyg/catalog'
CMD
run <<'CMD'
for i in naive catalog; do
  docker save p00-02-hyg/$i:dev -o $i.tar && mkdir saved-$i && tar -xf $i.tar -C saved-$i
  echo "$i: $(jq -r '.[0].Layers | length' saved-$i/manifest.json) layers, $(for l in $(jq -r '.[0].Layers[]' saved-$i/manifest.json); do tar -tf saved-$i/$l; done | wc -l) filesystem entries"
done
CMD
run <<'CMD'
for i in naive catalog; do
  echo "$i image, Trivy 0.76.1 vulnerability scan of the saved image:"
  trivy image --quiet --input $i.tar --format json --scanners vuln | jq -r '
    [.Results[]? | .Class as $c | (.Vulnerabilities // [])[] | {c: $c, s: .Severity}] as $v
    | ["os-pkgs","lang-pkgs"][] as $c
    | [$v[] | select(.c == $c)] as $m
    | "  \($c): \($m | length) total (" + (["CRITICAL","HIGH","MEDIUM","LOW","UNKNOWN"] | map(. as $s | "\($s) \([$m[] | select(.s == $s)] | length)") | join(", ")) + ")"'
done
CMD
run <<'CMD'
trivy image --quiet --input catalog.tar --format json --scanners vuln | jq -r '.Results[]? | .Class as $c | (.Vulnerabilities // [])[] | "\($c) \(.VulnerabilityID) \(.PkgName) \(.InstalledVersion) \(.Severity)"'
CMD
run <<'CMD'
docker run --rm -i ghcr.io/hadolint/hadolint@sha256:32dac94127fd60b7b7e3fbfc65e1383b9b5e25c9bfd7b8536de7a539fe68a12d /bin/hadolint --no-color - < df/naive; echo "exit=$?"
CMD
run <<'CMD'
for i in naive catalog; do echo "$i: User=$(docker image inspect --format '{{.Config.User}}' p00-02-hyg/$i:dev)"; done
CMD
run <<'CMD'
docker run --rm --read-only --cap-drop=ALL --security-opt=no-new-privileges --entrypoint sh p00-02-hyg/naive:dev -c 'echo "uid in the naive container: $(id -u)"; for t in sh curl wget git gcc make; do command -v $t >/dev/null && echo "$t: present" || echo "$t: absent"; done'
CMD

echo '## step 3e: glibc against musl, and a binary that needs neither'
run <<'CMD'
docker create --name p00-02-hyg-cp p00-02-hyg/catalog:dev > /dev/null && docker cp p00-02-hyg-cp:/catalog bin-catalog && docker rm p00-02-hyg-cp > /dev/null
file -b bin-catalog | sed -E 's/, (Go )?BuildID.*//'
CMD
run <<'CMD'
mkdir -p empty
cat > df/glibc <<'EOF'
# debian:trixie-slim (glibc) and alpine:3.23 (musl), each pinned by digest
FROM debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS src
FROM alpine@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2
COPY --from=src /usr/bin/id /glibc-id
EOF
docker build -q -f df/glibc -t p00-02-hyg/glibc-on-musl:dev empty > /dev/null && echo built
docker create --name p00-02-hyg-cp p00-02-hyg/glibc-on-musl:dev > /dev/null && docker cp p00-02-hyg-cp:/glibc-id bin-glibc-id && docker rm p00-02-hyg-cp > /dev/null
file -b bin-glibc-id | sed -E 's/, (Go )?BuildID.*//'
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 /usr/bin/id -u
CMD
run <<'CMD'
docker run --rm --user 65532:65532 --read-only --cap-drop=ALL --security-opt=no-new-privileges p00-02-hyg/glibc-on-musl:dev /glibc-id -u; echo "exit=$?"
CMD
ok "the glibc binary does not start on Alpine and the catalog binary is static" "! docker run --rm --read-only --cap-drop=ALL p00-02-hyg/glibc-on-musl:dev /glibc-id -u >/dev/null 2>&1 && file -b bin-catalog | grep -q 'statically linked'"
echo

echo '## step 3f: the base image policy as a check'
run <<'CMD'
unpinned() { grep -E '^FROM ' "$1" | grep -v -E '@sha256:[0-9a-f]{64}'; }
echo "FROM lines of the catalog Dockerfile:"; grep -E '^FROM ' catalog/Dockerfile | sed -E 's/@sha256:([0-9a-f]{12})[0-9a-f]+/@sha256:\1.../'
echo "not pinned by digest: $(unpinned catalog/Dockerfile | wc -l | tr -d ' ')"
printf 'FROM alpine:latest\nRUN true\n' > df/control
echo "control, a Dockerfile with a floating tag, not pinned by digest: $(unpinned df/control | wc -l | tr -d ' ')"
CMD
ok "the check passes the catalog and catches the control" "[ \"\$(unpinned catalog/Dockerfile | wc -l)\" = 0 ] && [ \"\$(unpinned df/control | wc -l)\" = 1 ]"
echo
run <<'CMD'
grep -E '^FROM ' catalog/Dockerfile | sed -n -E 's/^FROM ([^@ ]+)@(sha256:[0-9a-f]+).*/\1 \2/p' | while read -r ref pinned; do
  now=$(docker buildx imagetools inspect "$ref" | awk '/^Digest:/ {print $2; exit}')
  if [ -z "$now" ]; then echo "$ref: could not resolve the tag"
  elif [ "$now" = "$pinned" ]; then echo "$ref: the tag still points at the pinned digest"
  else echo "$ref: the tag has moved on, now ${now:0:19}..., pinned ${pinned:0:19}..."
  fi
done
CMD

echo '## step 7a: clean up and check nothing is left'
run <<'CMD'
docker image ls -q --filter 'reference=p00-02-hyg/*' | sort -u | xargs -r docker image rm -f > /dev/null
docker ps -a --filter name=p00-02-hyg --format '{{.Names}} {{.Status}}'
docker image ls --filter 'reference=p00-02-hyg/*' --format '{{.Repository}}:{{.Tag}}'
CMD
echo "the temporary directory is removed on exit; nothing was written in the repository"
echo '## done'
exit "$FAIL"
