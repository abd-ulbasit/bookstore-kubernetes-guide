#!/usr/bin/env bash
# Run a command on code you have not read yet: in a container with no network, a
# read-only root filesystem, no capabilities, an unprivileged user and limits.
#
#   box.sh build              build the Go toolbox image (needs the network)
#   box.sh go DIR CMD...      run CMD in DIR with Go, delve, staticcheck and git
#   box.sh py DIR CMD...      run CMD in DIR with Python
#
# DIR is mounted read-only. BOX_RW=1 makes it writable, for a copy you can
# throw away. With Colima, DIR must be under your home directory: a mount from
# anywhere else arrives empty. A container shares the host's kernel, so this
# limits what hostile code can reach; it is not a virtual machine.
set -euo pipefail

IMAGE=p20-06-box
# python 3.14.11-slim-bookworm
PYTHON=python@sha256:4d84f2ac464feeb211ba2fdc3e8766446938404b01ab71b16171404119d20b85
here=$(cd "$(dirname "$0")" && pwd)

case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac

kind=${1:?usage: box.sh build | go DIR CMD... | py DIR CMD...}
shift
if [ "$kind" = build ]; then
  exec docker build -t "$IMAGE" "$here/tools"
fi
dir=$(cd "${1:?a directory}" && pwd)
shift
mode=ro
[ "${BOX_RW:-0}" = 1 ] && mode=rw
uid=$(id -u)
[ "$uid" = 0 ] && uid=65532

# Docker refuses more CPUs than the engine has.
cpus=$(docker info --format '{{.NCPU}}')
[ "$cpus" -le 4 ] || cpus=4

flags=(--rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges
  --user "$uid:$uid" --pids-limit 512 --memory 2g --memory-swap 2g --cpus "$cpus"
  --tmpfs /tmp:exec,mode=1777 -v "$dir:/src:$mode" -w /src -e HOME=/tmp -e XDG_CONFIG_HOME=/tmp/.config)

case "$kind" in
  go)
    # The cache starts as a copy of the image's, so nothing one run compiles is
    # seen by the next.
    # BOX_PEAK=1 reports the container's peak memory, tmpfs included.
    exec docker run "${flags[@]}" -e GOCACHE=/tmp/gocache -e GOPROXY=off -e GOFLAGS=-mod=readonly \
      -e CGO_ENABLED=1 -e BOX_PEAK="${BOX_PEAK:-}" "$IMAGE" sh -c 'cp -r /opt/gocache /tmp/gocache || exit 2
        "$@"; rc=$?
        [ -z "$BOX_PEAK" ] || awk "{printf \"peak memory of this container: %d MiB\\n\", \$1/1048576}" /sys/fs/cgroup/memory.peak
        exit $rc' sh "$@" ;;
  py)
    exec docker run "${flags[@]}" -e PYTHONDONTWRITEBYTECODE=1 "$PYTHON" "$@" ;;
  *) echo "unknown kind: $kind" >&2; exit 2 ;;
esac
