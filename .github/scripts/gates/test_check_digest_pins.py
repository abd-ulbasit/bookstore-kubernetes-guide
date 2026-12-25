"""Tests of check_digest_pins.py. They ask no registry."""

import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_digest_pins as pins  # noqa: E402

# Built here, so that no literal reference in this file is read as a pin.
HEX = "ab" * 32
AT = "@sha256:"
DIGEST = "sha256:" + HEX


def found(text):
    return [p for m in pins._REF.finditer(text) if (p := pins.parse(m.group(1), m.group(2)))]


class Extraction(unittest.TestCase):
    def test_full_references(self):
        for name, host, repo in (
            ("busybox", pins.HUB, "library/busybox"),
            ("postgres:16.16-alpine", pins.HUB, "library/postgres"),
            ("apache/kafka", pins.HUB, "apache/kafka"),
            ("docker.io/library/redis:8", pins.HUB, "library/redis"),
            ("quay.io/debezium/connect", "quay.io", "debezium/connect"),
            ("oci://ghcr.io/a/b", "ghcr.io", "a/b"),
            ("registry.k8s.io/etcd:3.6.18-0", "registry.k8s.io", "etcd"),
        ):
            with self.subTest(name):
                self.assertEqual(found(f"image: {name}{AT}{HEX} # note"), [(host, repo, DIGEST)])
                self.assertEqual(found(f"--set image='{name}{AT}{HEX}',x"), [(host, repo, DIGEST)])

    def test_left_out(self):
        for name in (
            "",
            "v1.6.2",
            "1.7.4",
            "tag: 2.0.4",
            "alpine-v19.7.0",
            "v20230606-42a2262b",
            "$SIG/csi-attacher:v4.13.1",
            "${REG}/app",
            "ghcr.io/<OWNER>/app",
            "$CAPI_V",
            "localhost:5001/catalog",
            "lab-registry:5000/bookstore/catalog",
            "registry.p07.svc.cluster.local:5000/app",
            "10.0.0.5:5000/app",
            "example.invalid/app",
            "registry.example/etcd:3.7.0",
            "registry.example.com/app",
        ):
            with self.subTest(name):
                self.assertEqual(found(f"image: {name}{AT}{HEX}"), [])

    def test_zero_digest_and_wrong_length(self):
        self.assertEqual(found(f"busybox{AT}{'0' * 64}"), [])
        self.assertEqual(found(f"busybox{AT}{HEX}a"), [])

    def test_collect_names_every_place(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a.md").write_text(f"x\nbusybox{AT}{HEX}\n")
            (root / "b.sh").write_text(f"I=busybox:1{AT}{HEX}\n")
            got = pins.collect(root, [root / "a.md", root / "b.sh"])
        self.assertEqual(got, {(pins.HUB, "library/busybox", DIGEST): ["a.md:2", "b.sh:1"]})


PIN = ("quay.io", "a/b", DIGEST)


def answers(*statuses):
    """A sender that gives these statuses in turn, then repeats the last."""
    left = list(statuses)

    def send(url, headers, method="HEAD"):
        return (left.pop(0) if len(left) > 1 else left[0]), {}, b""

    return send


class Asking(unittest.TestCase):
    def test_retries_before_calling_a_pin_missing(self):
        waits = []
        self.assertEqual(pins.check(PIN, answers(404, 0, 503, 200), waits.append), 200)
        self.assertEqual(waits, [5, 15, 45])
        waits.clear()
        self.assertEqual(pins.check(PIN, answers(404), waits.append), 404)
        self.assertEqual(len(waits), pins.ATTEMPTS - 1)

    def test_takes_an_anonymous_token(self):
        def send(url, headers, method="HEAD"):
            if url.startswith("https://auth/token"):
                return 200, {}, b'{"token": "t"}'
            if headers.get("Authorization") == "Bearer t":
                return 200, {}, b""
            return 401, {"WWW-Authenticate": 'Bearer realm="https://auth/token",service="s"'}, b""

        self.assertEqual(pins.ask(PIN, send), 200)

    def test_report_fails_and_lists(self):
        other = ("ghcr.io", "c/d", DIGEST)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = pins.report({PIN: ["a.md:1"], other: ["b.md:2"]}, {PIN: 404, other: 429})
        self.assertEqual(code, 1)
        for text in ("MISSING", "quay.io/a/b@" + DIGEST, "a.md:1", "NOT CHECKED", "b.md:2"):
            self.assertIn(text, out.getvalue())
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(pins.report({PIN: []}, {PIN: 200}), 0)


if __name__ == "__main__":
    unittest.main()
