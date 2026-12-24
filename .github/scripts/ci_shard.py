#!/usr/bin/env python3
"""Split the items a security-scan run discovered into a few shards.

    ci_shard.py images | govulncheck      directories on stdin; write the job
                                          matrix to GITHUB_OUTPUT
    ci_shard.py builders                  check every golang builder stage
                                          against GO_VERSION and
                                          SERVICES_GO_VERSION (environment)

The split is deterministic: heaviest first, each into the lightest shard that
has room, ties by name. A new item needs no entry here: it gets the default
weight. A wrong weight costs time, never a check.
"""

from __future__ import annotations

import json
import math
import os
import re
import sys
from pathlib import Path

EXAMPLES = "full-guide/examples/"
# Shards in a full run, and the most items in one. security-scan.yml has one set
# of upload steps for each of SLOTS places, and a test compares the two. More
# items than SHARDS * SLOTS adds a shard.
SHARDS = {"images": 6, "govulncheck": 2}
SLOTS = 5
# The Part 20 modules that run on their own Go release, SERVICES_GO_VERSION in
# security-scan.yml, and for each the directory of the Dockerfile that compiles
# it. services/unfamiliar has none of its own: box.sh runs its programs in the
# unfamiliar/tools image. They are scanned together, in one shard.
SERVICES_TOOLCHAIN = {
    "services/faster": "services/faster",
    "services/orders": "services/orders",
    "services/stock": "services/stock",
    "services/stockwatch": "services/stockwatch",
    "services/unfamiliar": "services/unfamiliar/tools",
    "services/unfamiliar/tools": "services/unfamiliar/tools",
}
# A lab image on purpose on a newer release than the module is scanned with:
# 19.02's Go steps compare runtime defaults and print go1.27.5. No reader ships it.
EXEMPT_BUILDERS = {"security-lab/labs/19-02-goruntime"}
# Outside services/, the one builder that is not alpine.
VARIANT_BUILDERS = {"security-lab/fake-device-plugin"}
# A FROM line that starts from the official Go image, however it is written.
GOLANG_FROM = re.compile(r"^\s*FROM\s+(--\S+\s+)*((docker\.io/)?library/)?golang(?=[:@\s]|$)", re.IGNORECASE)
# Seconds of work, the mean of the full runs of pull requests 245 and 246.
# An unlisted item is taken to be a slow one.
DEFAULT = {"images": 100, "govulncheck": 15}
WEIGHTS = {
    "images": {
        "bookstore/app/catalog": 60, "bookstore/app/orders": 51, "bookstore/app/payments-worker": 55,
        "bookstore/app/storefront": 46, "bookstore/ml/serve": 86, "bookstore/ml/tracking": 157,
        "bookstore/ml/train": 88, "bookstore/operator": 104, "bookstore-platform/app/catalog": 59,
        "bookstore-platform/app/events": 56, "bookstore-platform/app/orders": 52,
        "bookstore-platform/app/payments-gateway": 60, "bookstore-platform/app/payments-worker": 46,
        "bookstore-platform/app/recommendations": 52, "bookstore-platform/app/search": 52,
        "controller-engineering": 124, "etcd-operator": 114, "external-controller": 112, "ops-scripts/python": 62,
        "partition-lab": 116, "security-lab/fake-device-plugin": 60, "security-lab/labs/13-06-kafka": 55,
        "security-lab/labs/19-02-goruntime": 40, "services/postgres-plans": 89,
    },
    "govulncheck": {
        "bookstore/operator": 6, "controller-engineering": 21, "etcd-operator": 14, "external-controller": 4,
        "partition-lab": 14, "security-lab/fake-device-plugin": 4, "bookstore-platform/app/search": 4,
        "bookstore/app/catalog": 4,
    },
}


def balance(items, weights, default, shards, limit):
    """Lists of items. Each is in one list, and no list is longer than `limit`."""
    items = sorted(set(items))
    if not items:
        return []
    count = min(len(items), max(shards, math.ceil(len(items) / limit)))
    bins = [[] for _ in range(count)]
    loads = [0] * count
    for item in sorted(items, key=lambda i: (-weights.get(i, default), i)):
        weight = weights.get(item, default)
        target = min((i for i in range(count) if len(bins[i]) < limit), key=lambda i: (loads[i], i))
        bins[target].append(item)
        loads[target] += weight
    return [sorted(b) for b in bins]


def short(directory):
    return directory[len(EXAMPLES):] if directory.startswith(EXAMPLES) else directory


def plan(kind, dirs):
    """The `include` list of a job matrix."""
    weights = {EXAMPLES + name: weight for name, weight in WEIGHTS[kind].items()}
    limit = SLOTS if kind == "images" else max(1, len(dirs))
    own = set()
    if kind == "govulncheck":
        own = {EXAMPLES + name for name in SERVICES_TOOLCHAIN}
    shards = balance([d for d in dirs if d not in own], weights, DEFAULT[kind], SHARDS[kind], limit)
    if kind == "govulncheck":
        shards = [(shard, "") for shard in shards]
        services = sorted(own.intersection(dirs))
        if services:
            shards.append((services, "services"))
        return [{"shard": n, "toolchain": release, "modules": shard} for n, (shard, release) in enumerate(shards, 1)]
    out = []
    for n, shard in enumerate(shards, 1):
        slots = []
        for directory in shard:
            # The name, category and matrix environment of the one-job-per-image
            # layout. Code scanning matches alerts by them.
            name = short(directory).replace("/", "-")
            slots.append({"dir": directory, "name": name, "category": f"image-{name}", "env": {"dir": directory}})
        out.append({"shard": n, "slots": slots})
    return out


def check_builders(root, go_version, services_version):
    """(builder lines seen, failures) for the Dockerfiles under root/EXAMPLES.

    govulncheck's verdict on the standard library holds for an image only when
    the image is built with the release the module was scanned with. This reads
    the tag, not the digest; Docker uses the digest, so change both together.
    """
    examples = Path(root) / EXAMPLES
    listed = set(SERVICES_TOOLCHAIN.values())
    seen, failures, built = [], [], set()
    for path in sorted(examples.rglob("Dockerfile*")):
        directory = path.parent.relative_to(examples).as_posix()
        if not path.is_file() or directory in EXEMPT_BUILDERS:
            continue
        version = services_version if directory in listed else go_version
        release = re.escape(version)
        # Under services/ (and VARIANT_BUILDERS): a digest, on any of three
        # variants. Everywhere else: alpine, with or without a digest.
        if directory.startswith("services/") or directory in VARIANT_BUILDERS:
            shape = rf"FROM golang:{release}-(alpine[0-9.]*|bookworm|trixie)@sha256:[0-9a-f]{{64}}( AS (build|source))?"
        else:
            shape = rf"FROM golang:{release}-alpine(@sha256:[0-9a-f]{{64}})? AS build"
        for line in path.read_text(encoding="utf-8").splitlines():
            if not GOLANG_FROM.match(line):
                continue
            where = f"{path.relative_to(root).as_posix()}: {line}"
            seen.append(where)
            built.add(directory)
            if not re.fullmatch(shape, line):
                failures.append(f"{where}\n    wants golang:{version}-<variant>@sha256:<digest>")
    for directory in sorted(listed - built):
        failures.append(f"{EXAMPLES}{directory}: listed in SERVICES_TOOLCHAIN, and no Dockerfile there "
                        "starts from golang")
    if not seen:
        failures.append("no Go builder stages found; refusing to pass an empty check")
    return seen, failures


def builders():
    go_version, services_version = os.environ.get("GO_VERSION"), os.environ.get("SERVICES_GO_VERSION")
    if not go_version or not services_version:
        print("GO_VERSION and SERVICES_GO_VERSION must both be set", file=sys.stderr)
        return 2
    seen, failures = check_builders(".", go_version, services_version)
    print("\n".join(seen))
    for failure in failures:
        print(f"FAIL: {failure}")
    if not failures:
        print(f"OK: services/ modules in SERVICES_TOOLCHAIN build on {services_version}, "
              f"every other Go builder on {go_version}")
    return 1 if failures else 0


def main(argv):
    if argv == ["builders"]:
        return builders()
    if len(argv) != 1 or argv[0] not in SHARDS:
        print(__doc__, file=sys.stderr)
        return 2
    dirs = [line for line in sys.stdin.read().splitlines() if line]
    compact = lambda value: json.dumps(value, separators=(",", ":"))  # noqa: E731
    if argv[0] == "images":
        lines = [f"image_shards={compact(plan('images', dirs))}"]
    else:
        lines = [f"go_shards={compact(plan('govulncheck', dirs))}", f"modules={compact(sorted(dirs))}"]
    print("\n".join(lines))
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
