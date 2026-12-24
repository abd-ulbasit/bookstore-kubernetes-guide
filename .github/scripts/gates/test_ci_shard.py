"""Tests for .github/scripts/ci_shard.py, which splits discovered items into shards."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
REPO = HERE.parents[3]
SCRIPT = HERE.parents[1] / "ci_shard.py"
sys.path.insert(0, str(SCRIPT.parent))

import ci_shard  # noqa: E402

EXAMPLES = "full-guide/examples"


def names(shards):
    return [item for shard in shards for item in shard]


class Balance(unittest.TestCase):
    def test_every_item_is_in_exactly_one_shard(self):
        items = [f"i{n}" for n in range(23)]
        shards = ci_shard.balance(items, {}, default=10, shards=6, limit=5)
        self.assertEqual(sorted(names(shards)), sorted(items))
        self.assertEqual(len(shards), 6)

    def test_deterministic_whatever_the_input_order(self):
        items = ["a", "b", "c", "d", "e"]
        weights = {"a": 5, "b": 5, "c": 3}
        self.assertEqual(ci_shard.balance(items, weights, 3, 2, 5),
                         ci_shard.balance(items[::-1], weights, 3, 2, 5))

    def test_balanced_by_weight(self):
        weights = {"big": 90, "a": 30, "b": 30, "c": 30}
        shards = ci_shard.balance(list(weights), weights, 1, 2, 5)
        self.assertEqual(sorted(map(sorted, shards)), [["a", "b", "c"], ["big"]])

    def test_a_new_item_gets_the_default_weight(self):
        shards = ci_shard.balance(["new", "a", "b"], {"a": 10, "b": 10}, default=100, shards=2, limit=5)
        self.assertIn(["new"], shards)

    def test_no_shard_exceeds_the_limit_and_shards_are_added(self):
        items = [f"i{n}" for n in range(31)]
        shards = ci_shard.balance(items, {}, 10, shards=6, limit=5)
        self.assertEqual(len(shards), 7)
        self.assertLessEqual(max(map(len, shards)), 5)

    def test_the_limit_holds_when_one_item_is_far_heavier(self):
        shards = ci_shard.balance([f"i{n}" for n in range(10)], {"i0": 1000}, 1, shards=2, limit=5)
        self.assertEqual([len(s) for s in shards], [5, 5])

    def test_fewer_items_than_shards(self):
        self.assertEqual(ci_shard.balance(["a"], {}, 1, 6, 5), [["a"]])
        self.assertEqual(ci_shard.balance([], {}, 1, 6, 5), [])


class Plans(unittest.TestCase):
    def test_images_keep_their_name_category_and_matrix_environment(self):
        dirs = [f"{EXAMPLES}/bookstore/app/orders", f"{EXAMPLES}/etcd-operator"]
        slots = [slot for shard in ci_shard.plan("images", dirs) for slot in shard["slots"]]
        by_dir = {s["dir"]: s for s in slots}
        orders = by_dir[f"{EXAMPLES}/bookstore/app/orders"]
        self.assertEqual(orders["name"], "bookstore-app-orders")
        self.assertEqual(orders["category"], "image-bookstore-app-orders")
        self.assertEqual(orders["env"], {"dir": f"{EXAMPLES}/bookstore/app/orders"})

    def test_the_services_modules_share_one_shard_on_their_release(self):
        # box.sh runs services/unfamiliar in the unfamiliar/tools image, so the
        # builder check alone would not miss it if it left the list.
        self.assertIn("services/unfamiliar", ci_shard.SERVICES_TOOLCHAIN)
        services = [f"{EXAMPLES}/{name}" for name in sorted(ci_shard.SERVICES_TOOLCHAIN)]
        for directory in services:
            self.assertTrue((REPO / directory / "go.mod").is_file(), directory)
        shards = ci_shard.plan("govulncheck", ["a", *services, "b", "c"])
        self.assertEqual([s["modules"] for s in shards if s["toolchain"] == "services"], [services])
        self.assertEqual(sorted(m for s in shards if not s["toolchain"] for m in s["modules"]), ["a", "b", "c"])
        self.assertEqual([s["shard"] for s in shards], list(range(1, len(shards) + 1)))
        self.assertEqual([s["toolchain"] for s in ci_shard.plan("govulncheck", services[:1])], ["services"])
        self.assertEqual([s["toolchain"] for s in ci_shard.plan("govulncheck", ["a"])], [""])
        workflow = (REPO / ".github/workflows/security-scan.yml").read_text(encoding="utf-8")
        self.assertIn("matrix.toolchain == 'services' && env.SERVICES_GO_VERSION || env.GO_VERSION", workflow)

    def test_modules(self):
        shards = ci_shard.plan("govulncheck", ["b", "a", "c"])
        self.assertEqual(sorted(s["shard"] for s in shards), [1, 2])
        self.assertEqual(sorted(m for s in shards for m in s["modules"]), ["a", "b", "c"])

    def test_the_tree_fits_the_slots(self):
        dirs = sorted({p.parent.relative_to(REPO).as_posix() for p in (REPO / EXAMPLES).rglob("Dockerfile")
                       if ".terraform" not in p.parts})
        shards = ci_shard.plan("images", dirs)
        self.assertEqual(sorted(s["dir"] for shard in shards for s in shard["slots"]), dirs)
        self.assertEqual(len(shards), max(6, -(-len(dirs) // ci_shard.SLOTS)))
        self.assertLessEqual(max(len(s["slots"]) for s in shards), ci_shard.SLOTS)

    def test_no_stale_weight(self):
        for name in ci_shard.WEIGHTS["images"]:
            path = name
            self.assertTrue((REPO / EXAMPLES / path / "Dockerfile").is_file(), path)
        for name in ci_shard.WEIGHTS["govulncheck"]:
            self.assertTrue((REPO / EXAMPLES / name / "go.mod").is_file(), name)


class Builders(unittest.TestCase):
    DIGEST = "@sha256:" + "a" * 64

    def check(self, changes=None):
        """Run the check on a small tree: every listed directory, and one other."""
        lines = {d: f"FROM golang:2.0.0-bookworm{self.DIGEST} AS build"
                 for d in ci_shard.SERVICES_TOOLCHAIN.values()}
        lines["app"] = "FROM golang:1.0.0-alpine AS build"
        lines.update(changes or {})
        with tempfile.TemporaryDirectory() as tmp:
            for directory, line in lines.items():
                path = Path(tmp, EXAMPLES, directory)
                path.mkdir(parents=True)
                (path / "Dockerfile").write_text(line + "\n", encoding="utf-8")
            return ci_shard.check_builders(tmp, "1.0.0", "2.0.0")[1]

    def assert_one_failure(self, directory, line):
        failures = self.check({directory: line})
        self.assertEqual(len(failures), 1, failures)
        self.assertIn(f"{directory}/Dockerfile", failures[0])

    def test_a_matching_tree_passes(self):
        self.assertEqual(self.check(), [])

    def test_a_listed_module_on_another_release(self):
        self.assert_one_failure("services/stock", f"FROM golang:1.0.0-bookworm{self.DIGEST} AS build")

    def test_an_unlisted_module_on_the_services_release(self):
        self.assert_one_failure("app", "FROM golang:2.0.0-alpine AS build")
        self.assert_one_failure("services/consumer", f"FROM golang:2.0.0-bookworm{self.DIGEST} AS build")

    def test_a_builder_with_no_tag(self):
        self.assert_one_failure("app", f"FROM golang{self.DIGEST} AS build")
        self.assert_one_failure("app", f"FROM --platform=$BUILDPLATFORM docker.io/library/golang{self.DIGEST}")
        self.assert_one_failure("app", "FROM golang AS build")

    def test_only_alpine_outside_services(self):
        self.assert_one_failure("app", f"FROM golang:1.0.0-bookworm{self.DIGEST} AS build")
        self.assertEqual(self.check({"security-lab/fake-device-plugin":
                                     f"FROM golang:1.0.0-trixie{self.DIGEST} AS build"}), [])

    def test_a_services_builder_with_no_digest(self):
        self.assert_one_failure("services/orders", "FROM golang:2.0.0-alpine AS build")

    def test_a_listed_directory_that_no_longer_starts_from_golang(self):
        failures = self.check({"services/faster": "FROM scratch"})
        self.assertEqual(len(failures), 1, failures)
        self.assertIn("services/faster", failures[0])

    def test_the_tree_passes_on_the_workflow_releases(self):
        workflow = (REPO / ".github/workflows/security-scan.yml").read_text(encoding="utf-8")
        go, services = (re.search(rf"^  {name}: '([0-9.]+)'$", workflow, re.M).group(1)
                        for name in ("GO_VERSION", "SERVICES_GO_VERSION"))
        seen, failures = ci_shard.check_builders(REPO, go, services)
        self.assertEqual(failures, [])
        self.assertTrue(seen)


class Command(unittest.TestCase):
    def run_script(self, *args, stdin=""):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "out")
            proc = subprocess.run([sys.executable, str(SCRIPT), *args], input=stdin, capture_output=True, text=True,
                                  env={**os.environ, "GITHUB_OUTPUT": str(out)})
            text = out.read_text(encoding="utf-8") if out.exists() else ""
            return proc.returncode, dict(line.split("=", 1) for line in text.splitlines())

    def test_outputs(self):
        code, out = self.run_script("images", stdin=f"{EXAMPLES}/etcd-operator\n\n")
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out["image_shards"])[0]["slots"][0]["name"], "etcd-operator")
        code, out = self.run_script("govulncheck", stdin=f"{EXAMPLES}/etcd-operator\n")
        self.assertEqual(json.loads(out["modules"]), [f"{EXAMPLES}/etcd-operator"])
        self.assertEqual(len(json.loads(out["go_shards"])), 1)

    def test_nothing_left_in_a_draft_is_an_empty_list(self):
        _, out = self.run_script("images", stdin="\n")
        self.assertEqual(out["image_shards"], "[]")
        _, out = self.run_script("govulncheck", stdin="")
        self.assertEqual((out["go_shards"], out["modules"]), ("[]", "[]"))


if __name__ == "__main__":
    unittest.main()
