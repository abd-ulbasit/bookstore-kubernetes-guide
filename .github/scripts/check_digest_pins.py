#!/usr/bin/env python3
"""Ask each registry whether every pinned image still answers.

A digest pin works only while the registry keeps the manifest, and a registry
may remove one (a tag rebuilt nightly, a retention rule). Nothing in the
repository changes when that happens, so only asking finds it.

It reads the tracked files under full-guide and .github and takes each full
reference, name[:tag]@sha256:HEX. It leaves out lab transcripts, all-zero
digests, example hosts, local registries, and anything that is not a whole
reference: a shell variable, a <PLACEHOLDER>, a values-file tag such as
v1.2.3@sha256:HEX.

For each one it sends a HEAD for the manifest, with an anonymous token when the
registry asks for one. A request that does not answer 200 is tried again. Exit
0 when every pin answers, 1 with the list when one does not, 2 when there was
nothing to check.

    check_digest_pins.py [--root REPO] [--list]
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DIRS = ("full-guide", ".github")
ATTEMPTS = 4
ACCEPT = ",".join(
    (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)
HUB = "registry-1.docker.io"

# The whole run of characters before the @, so that a variable or a
# placeholder is seen and refused, not cut down to its tail.
_REF = re.compile(r"([A-Za-z0-9._<>${}\[\]/:-]*)@sha256:([0-9a-f]{64})(?![0-9a-f])")
_REPO = re.compile(r"[a-z0-9]+(?:[._-]+[a-z0-9]+)*(?:/[a-z0-9]+(?:[._-]+[a-z0-9]+)*)*")
_HOST = re.compile(r"[a-z0-9.-]+(?::[0-9]+)?")
_TAG = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._-]*")
# A name with no slash and no tag: an official image such as busybox. A
# version number has a dot or starts with v and a digit.
_BARE = re.compile(r"(?!v[0-9])[a-z][a-z0-9_-]*")


def parse(name: str, digest: str) -> tuple[str, str, str] | None:
    """(host, repository, digest) to ask for, or None if this is left out."""
    if set(digest) == {"0"}:
        return None
    name = name.removeprefix("oci://").removeprefix("docker://").lstrip(":[")
    tagged = False
    head, _, last = name.rpartition("/")
    if ":" in last:
        last, _, tag = last.partition(":")
        if not _TAG.fullmatch(tag):
            return None
        tagged = True
    path = f"{head}/{last}" if head else last
    first, slash, rest = path.partition("/")
    if slash and ("." in first or ":" in first or first == "localhost"):
        host, repo = first, rest
    else:
        if not slash and not tagged and not _BARE.fullmatch(path):
            return None
        host, repo = "docker.io", path
    if not _HOST.fullmatch(host) or not _REPO.fullmatch(repo) or is_local_or_example(host):
        return None
    if host == "docker.io":
        host, repo = HUB, repo if "/" in repo else f"library/{repo}"
    return host, repo, f"sha256:{digest}"


def is_local_or_example(host: str) -> bool:
    name = host.split(":")[0]
    try:
        address = ipaddress.ip_address(name)
    except ValueError:
        pass
    else:
        return not address.is_global
    if "." not in name:  # localhost, lab-registry:5000
        return True
    if name.endswith((".local", ".svc", ".internal", ".localhost", ".example", ".invalid", ".test")):
        return True
    return any(name == d or name.endswith("." + d) for d in ("example.com", "example.net", "example.org"))


def tracked_files(root: Path) -> list[Path]:
    out = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z", "--", *DIRS], check=True, capture_output=True
    ).stdout.decode()
    return [root / p for p in out.split("\0") if p and "/evidence/" not in p]


def collect(root: Path, files: list[Path]) -> dict[tuple[str, str, str], list[str]]:
    """Each pin, with the file:line places that name it."""
    pins: dict[tuple[str, str, str], list[str]] = {}
    for path in files:
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, FileNotFoundError, IsADirectoryError):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            for match in _REF.finditer(line):
                pin = parse(match.group(1), match.group(2))
                if pin:
                    pins.setdefault(pin, []).append(f"{path.relative_to(root)}:{number}")
    return pins


def request(url: str, headers: dict[str, str], method: str = "HEAD") -> tuple[int, dict, bytes]:
    """Status, headers, body. Status 0 is no answer at all."""
    req = urllib.request.Request(url, headers={"User-Agent": "digest-pin-check", **headers}, method=method)
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            return response.status, response.headers, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.headers, b""
    except (OSError, ValueError):
        return 0, {}, b""


def ask(pin: tuple[str, str, str], send=request) -> int:
    host, repo, digest = pin
    url = f"https://{host}/v2/{repo}/manifests/{digest}"
    headers = {"Accept": ACCEPT}
    status, reply, _ = send(url, headers)
    challenge = reply.get("WWW-Authenticate", "") if status == 401 else ""
    if not challenge.lower().startswith("bearer"):
        return status
    fields = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    query = {"scope": f"repository:{repo}:pull"}
    if "service" in fields:
        query["service"] = fields["service"]
    token_status, _, body = send(f"{fields.get('realm', '')}?{urllib.parse.urlencode(query)}", {}, "GET")
    if token_status != 200:
        return token_status
    try:
        answer = json.loads(body)
        headers["Authorization"] = "Bearer " + (answer.get("token") or answer["access_token"])
    except (ValueError, KeyError, TypeError):
        return 0
    return send(url, headers)[0]


def check(pin: tuple[str, str, str], send=request, sleep=time.sleep) -> int:
    """The last status: 200, or what the registry said after every attempt."""
    for attempt in range(ATTEMPTS):
        status = ask(pin, send)
        if status == 200:
            break
        if attempt < ATTEMPTS - 1:
            sleep(5 * 3**attempt)  # 5, 15, 45 seconds
    return status


def report(pins: dict, results: dict) -> int:
    bad = {pin: status for pin, status in results.items() if status != 200}
    for title, wanted in (
        ("MISSING: the registry says there is no such manifest", lambda s: s == 404),
        ("NOT CHECKED: no usable answer, so the pin is unproven", lambda s: s != 404),
    ):
        group = sorted(pin for pin, status in bad.items() if wanted(status))
        if not group:
            continue
        print(f"{title} ({len(group)}):")
        for host, repo, digest in group:
            print(f"  {host}/{repo}@{digest}  (status {bad[(host, repo, digest)]})")
            for place in pins[(host, repo, digest)]:
                print(f"      {place}")
    print(f"{len(results)} pins asked, {len(results) - len(bad)} answered, {len(bad)} did not")
    return 1 if bad else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--list", action="store_true", help="print the pins and ask nothing")
    args = parser.parse_args(argv)
    pins = collect(args.root, tracked_files(args.root))
    if not pins:
        print("no pinned image reference found: nothing was checked", file=sys.stderr)
        return 2
    if args.list:
        for host, repo, digest in sorted(pins):
            print(f"{host}/{repo}@{digest}")
        return 0
    with ThreadPoolExecutor(8) as pool:
        results = dict(zip(pins, pool.map(check, pins)))
    return report(pins, results)


if __name__ == "__main__":
    sys.exit(main())
