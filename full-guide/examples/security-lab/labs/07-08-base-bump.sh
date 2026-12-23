#!/usr/bin/env bash
# Chapter 07.08, steps 23a to 23e: the catalog image moves from
# distroless/static-debian12 to distroless/static-debian13. Tier A: it needs
# only Docker, no cluster. Recorded on a GitHub-hosted runner.
#
# What it shows. The catalog Dockerfile built twice from the same source, once
# with its final FROM line put back to the old base (pinned by the digest
# chapter 07.08 recorded) and once as committed. Trivy scans both images, the
# layer lists are compared with those of the two bases, the binary is compared
# byte for byte, and the new image is started as its own non-root user.
#
# What it creates. Two images, p07-08-bump:old and p07-08-bump:new, one
# container, p07-08-bump, on 127.0.0.1:$PORT (18080), and a temporary
# directory with Trivy and its database. The images, the container, the
# directory and the two distroless bases (if this script pulled them) are
# removed at the end; the Docker build cache stays. Nothing here reaches a
# cloud account: the downloads are Trivy (GitHub), its database, the Go
# modules and images (Docker Hub, gcr.io).
set +e

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "$*" >&2; exit 2; }

TRIVY_V=0.76.1
OLD_BASE=gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
NEW_BASE=gcr.io/distroless/static-debian13:nonroot
PORT=${PORT:-18080}
CTR=p07-08-bump
OLD=p07-08-bump:old NEW=p07-08-bump:new

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
CATALOG=$REPO/full-guide/examples/bookstore-platform/app/catalog
[ -f "$CATALOG/Dockerfile" ] || fail "not in the repository: $REPO"
# Refuse a remote Docker engine before the first docker call.
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) fail "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) fail "refusing to run: the Docker context points at a remote engine" ;; esac
docker info >/dev/null 2>&1 || fail "docker is not reachable"
for t in jq curl tar; do command -v $t >/dev/null 2>&1 || fail "$t is not installed"; done
for i in "$OLD" "$NEW"; do docker image inspect "$i" >/dev/null 2>&1 && fail "image $i exists; remove it first"; done
docker container inspect "$CTR" >/dev/null 2>&1 && fail "container $CTR exists; remove it first"

work=$(mktemp -d) && cd "$work" || exit 1
mkdir bin
export PATH="$work/bin:$PATH" TRIVY_CACHE_DIR="$work/trivy-cache" TRIVY_DISABLE_TELEMETRY=true
had_old=0 had_new=0
docker image inspect "$OLD_BASE" >/dev/null 2>&1 && had_old=1
docker image inspect "$NEW_BASE" >/dev/null 2>&1 && had_new=1
cleanup() {
  docker rm -f "$CTR" p07-08-bump-cp >/dev/null 2>&1
  docker image rm "$OLD" "$NEW" >/dev/null 2>&1
  [ "$had_old" = 0 ] && docker image rm "$OLD_BASE" >/dev/null 2>&1
  [ "$had_new" = 0 ] && docker image rm "$NEW_BASE" >/dev/null 2>&1
  cd / && rm -rf "$work"
}
trap cleanup EXIT

echo '## step 23a: Trivy, with the checksum checked before anything is unpacked'
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) TF=trivy_${TRIVY_V}_Linux-64bit.tar.gz TS=c7cbe3137fb8a48a17574bede3dd6beb16742d1e9772929940fc90082c39d9c0 ;;
  Darwin-arm64) TF=trivy_${TRIVY_V}_macOS-ARM64.tar.gz TS=11a9b6cd2752011b54f01ea4bd0dbfa9f0c41dc6538d5a3f9d23955f471bf4e5 ;;
  *) fail "no pinned Trivy checksum for this platform" ;;
esac
sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
base=https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_V
curl -fsSL -o trivy.tgz "$base/$TF" || fail "Trivy download failed"
pub=$(curl -fsSL "$base/trivy_${TRIVY_V}_checksums.txt" | awk -v n="$TF" '$2==n {print $1}')
[ "$(sha256_of trivy.tgz)" = "$TS" ] && [ "$pub" = "$TS" ] || fail "Trivy: CHECKSUM MISMATCH, not used"
tar -xzf trivy.tgz -C bin trivy || fail "Trivy did not unpack"
echo "trivy: sha256 ${TS:0:16}... matches the pin and the published checksums.txt"
run <<'CMD'
trivy --version | head -1
CMD

echo '## step 23b: the same source on the old base and on the new one'
export OLD_BASE NEW_BASE OLD NEW CATALOG work CTR PORT
docker pull -q "$OLD_BASE" >/dev/null && docker pull -q "$NEW_BASE" >/dev/null || fail "a base image did not pull"
sed "s#^FROM $NEW_BASE\$#FROM $OLD_BASE#" "$CATALOG/Dockerfile" > Dockerfile.old
grep -qx "FROM $OLD_BASE" Dockerfile.old || fail "the final FROM line was not found"
run <<'CMD'
diff "$work/Dockerfile.old" "$CATALOG/Dockerfile"
CMD
run <<'CMD'
docker image inspect "$NEW_BASE" --format '{{join .RepoDigests "\n"}}'
CMD
run <<'CMD'
docker build -q -t "$OLD" -f "$work/Dockerfile.old" "$CATALOG" >/dev/null && echo "built $OLD"
docker build -q -t "$NEW" "$CATALOG" >/dev/null && echo "built $NEW"
CMD
docker image inspect "$OLD" >/dev/null 2>&1 && docker image inspect "$NEW" >/dev/null 2>&1 || fail "a build failed"

echo '## step 23c: what Trivy finds in each image'
scan() {
  trivy image --quiet --scanners vuln --format json -o "$2" "$1" || return 1
  echo "$1: $(jq '[.Results[]?.Vulnerabilities[]?] | length' "$2") finding(s)"
  jq -r '.Results[]? | .Vulnerabilities[]? | "  " + .VulnerabilityID + " " + .PkgName + " " + .InstalledVersion + " -> " + (.FixedVersion // "no fix") + " " + .Severity' "$2" | sort
}
run <<'CMD'
scan "$OLD" "$work/old.json"
CMD
run <<'CMD'
scan "$NEW" "$work/new.json"
CMD
run <<'CMD'
jq -r '"database updated " + .UpdatedAt[0:10]' "$TRIVY_CACHE_DIR/db/metadata.json"
CMD
[ -s old.json ] && [ -s new.json ] || fail "a scan failed"

echo '## step 23d: which layers changed'
layers() { docker image inspect "$1" --format '{{range .RootFS.Layers}}{{println .}}{{end}}' | grep . | cut -c1-19; }
layers "$OLD_BASE" > old.base; layers "$OLD" > old.img
layers "$NEW_BASE" > new.base; layers "$NEW" > new.img
run <<'CMD'
cd "$work" && for s in old new; do
  n=$(wc -l < $s.base); total=$(wc -l < $s.img)
  if head -n $n $s.img | cmp -s - $s.base; then same="the first $n are the base's"; else same="the first $n DIFFER from the base's"; fi
  echo "$s: $total layers, $same, $((total - n)) added by the Dockerfile"
done
echo "base layers the two images share: $(sort old.base | comm -12 - <(sort new.base) | wc -l)"
echo "added layers, old then new:"; paste -d' ' <(tail -n 2 old.img) <(tail -n 2 new.img)
CMD
run <<'CMD'
for i in "$OLD" "$NEW"; do
  docker create --name p07-08-bump-cp "$i" >/dev/null && docker cp p07-08-bump-cp:/app/service - | tar -xOf - | sha256sum | awk -v i="$i" '{print i " /app/service sha256:" substr($1, 1, 16)}'
  docker rm p07-08-bump-cp >/dev/null
done
CMD
run <<'CMD'
for i in "$OLD" "$NEW"; do docker image inspect "$i" --format '{{.Config.User}} {{.Config.WorkingDir}} {{json .Config.Entrypoint}} {{json .Config.ExposedPorts}}'; done
CMD

# added IMAGE: the files in the two layers above the base (mode, owner, size and
# name, without the timestamps). The columns picked are GNU tar's (Linux, as
# recorded); macOS bsdtar lays them out differently and the size is left out.
added() {
  local d="$work/save-${1##*:}" l
  mkdir -p "$d" && docker save "$1" | tar -x -C "$d" || return 1
  for l in $(jq -r '.[0].Layers[-2:][]' "$d/manifest.json"); do tar --numeric-owner -tvf "$d/$l" | awk '{print $1, $2, $3, $NF}'; done
}
run <<'CMD'
added "$OLD" > "$work/old.files"; added "$NEW" > "$work/new.files"
cat "$work/new.files"
cmp -s "$work/old.files" "$work/new.files" && echo "the same entries in both images"
CMD
# Two empty listings compare equal, so the run stops unless both have entries.
[ -s old.files ] && [ -s new.files ] || fail "a layer listing is empty"

echo '## step 23e: the new image starts as its non-root user, read-only and with no capabilities'
run <<'CMD'
docker run -d --name "$CTR" --read-only --cap-drop ALL --security-opt no-new-privileges -p 127.0.0.1:$PORT:8080 "$NEW" >/dev/null && echo "started"
CMD
for _ in $(seq 1 30); do curl -fsS -m 2 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break; sleep 1; done
run <<'CMD'
curl -fsS -m 2 "http://127.0.0.1:$PORT/healthz"; echo
docker top "$CTR" -o pid,uid,gid,args
docker logs "$CTR" | jq -r .msg
CMD
# The guard: the run stops here if the service is not up as UID 65532.
curl -fsS -m 2 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 || fail "the service did not answer"
[ "$(docker top "$CTR" -o pid,uid | awk 'END {print $2}')" = 65532 ] || fail "the process is not UID 65532"
echo '## done'
