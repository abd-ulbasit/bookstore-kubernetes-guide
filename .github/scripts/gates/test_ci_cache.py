"""What the workflows may put in, and take from, the Actions cache.

Only a run on main (a push or a schedule) saves the Trivy database and the Go
caches; a pull request restores them. The release path restores nothing.
"""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

WORKFLOWS = Path(__file__).resolve().parents[2] / "workflows"
MAIN_ONLY = ("github.ref == 'refs/heads/main'",
             "(github.event_name == 'push' || github.event_name == 'schedule')")
RELEASE = ("bookstore-release", "bookstore-pipeline")


def load():
    return {p.stem: yaml.safe_load(p.read_text(encoding="utf-8")) for p in sorted(WORKFLOWS.glob("*.yml"))}


def steps(workflows):
    for name, data in workflows.items():
        for job, body in data["jobs"].items():
            for step in body.get("steps", []):
                yield name, job, step


def action(step):
    return step.get("uses", "").split("@")[0]


class Caches(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflows = load()

    def found(self, *actions):
        return [(w, j, s) for w, j, s in steps(self.workflows) if action(s) in actions]

    def test_only_main_saves(self):
        saves = self.found("actions/cache/save")
        self.assertEqual({(w, j) for w, j, _ in saves},
                         {("security-scan", "trivy"), ("security-scan", "govulncheck"),
                          ("example-trees-check", "go-services")})
        for workflow, job, step in saves:
            with self.subTest(job=f"{workflow}/{job}"):
                for part in MAIN_ONLY:
                    self.assertIn(part, step["if"])
                self.assertNotIn("always()", step["if"])
                self.assertNotIn("||", step["if"].replace(MAIN_ONLY[1], ""))
                triggers = self.workflows[workflow].get("on", self.workflows[workflow].get(True))
                self.assertTrue({"push", "schedule"} & set(triggers))

    def test_no_action_saves_on_its_own(self):
        # actions/cache saves at the end of any run. lychee's results are the
        # one use of it: a pull request's copy is visible to that pull request only.
        self.assertEqual([(w, j) for w, j, _ in self.found("actions/cache")], [("link-check", "lychee")])
        for workflow, job, step in self.found("aquasecurity/trivy-action", "aquasecurity/setup-trivy",
                                              "actions/setup-go"):
            with self.subTest(job=f"{workflow}/{job}", step=step.get("name")):
                value = step.get("with", {}).get("cache", None)
                if action(step) == "aquasecurity/setup-trivy":
                    self.assertIn(value, (None, "false", False))
                else:
                    self.assertIn(value, ("false", False))

    def test_every_restore_matches_its_save(self):
        # The cache version is a hash of the path list: a different list never hits.
        saved = {(w, j): s["with"] for w, j, s in self.found("actions/cache/save")}
        restored = self.found("actions/cache/restore")
        paths = {s["with"]["path"].strip() for _, _, s in restored}
        self.assertEqual(paths, {w["path"].strip() for w in saved.values()})
        for workflow, job, step in restored:
            if (workflow, job) in saved:
                self.assertEqual(step["with"]["key"], saved[workflow, job]["key"])
        self.assertIn(("security-scan", "image-scan"), [(w, j) for w, j, _ in restored])

    def test_release_restores_nothing(self):
        for name in RELEASE:
            text = (WORKFLOWS / f"{name}.yml").read_text(encoding="utf-8")
            for word in ("actions/cache", "cache-from", "cache: true", "trivy-action"):
                self.assertNotIn(word, text, f"{name}: {word}")

    def test_no_pull_request_target(self):
        for name, data in self.workflows.items():
            self.assertNotIn("pull_request_target", data.get("on", data.get(True)), name)


if __name__ == "__main__":
    unittest.main()
