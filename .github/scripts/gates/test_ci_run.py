"""Tests for .github/scripts/ci_run.py, which runs every item of one shard.

The tools are stand-ins on PATH. Each records its arguments, writes the file it
was asked for, and fails when FAIL_ON names a word in its arguments.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
SCRIPT = HERE.parents[1] / "ci_run.py"

TOOL = r'''#!/usr/bin/env python3
import os, signal, sys
name, args = os.path.basename(sys.argv[0]), sys.argv[1:]
line = " ".join([name, *args])
with open(os.environ["CALLS"], "a") as handle:
    handle.write(f"{os.getcwd()}|{line}\n")
if name == "go" and args[:2] == ["env", "GOPATH"]:
    print(os.environ["FAKE_GOPATH"]); sys.exit(0)
if name == "go" and args[:1] == ["list"]:
    if os.environ.get("LIST_FAILS_ON", "\0") in os.getcwd():
        sys.exit(1)
    if os.environ.get("TOOLS_ONLY", "\0") not in os.getcwd():
        print("example.com/x")
    sys.exit(0)
for variable, how in (("FAIL_ON", "fail"), ("CRASH_ON", "crash"), ("SILENT_ON", "silent")):
    word = os.environ.get(variable)
    if word and word in line + " " + os.getcwd():
        if how == "crash":
            os.kill(os.getpid(), signal.SIGKILL)
        sys.exit(1 if how == "fail" else 0)
out = None
if "--output" in args:
    value = args[args.index("--output") + 1]
    out = value.split("dest=")[1] if "dest=" in value else value
if out:
    with open(out, "w") as handle:
        handle.write('{"Results": []}')
'''


class RunCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        bin_dir = self.tmp / "bin"
        (self.tmp / "gopath/bin").mkdir(parents=True)
        bin_dir.mkdir()
        for path in [bin_dir / n for n in ("docker", "trivy", "go", "terraform")] + [self.tmp / "gopath/bin/govulncheck"]:
            path.write_text(TOOL, encoding="utf-8")
            path.chmod(0o755)
        self.bin = bin_dir

    def run_script(self, kind, items, **env):
        out, summary, calls = self.tmp / "out", self.tmp / "summary", self.tmp / "calls"
        for path in (out, summary, calls):
            path.write_text("", encoding="utf-8")
        proc = subprocess.run(
            [sys.executable, str(SCRIPT), kind], capture_output=True, text=True, cwd=self.tmp,
            env={**os.environ, "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}", "ITEMS": json.dumps(items),
                 "OUT": str(self.tmp / "results"), "CALLS": str(calls), "FAKE_GOPATH": str(self.tmp / "gopath"),
                 "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_WORKSPACE": str(self.tmp), **env})
        self.calls = [line.split("|", 1) for line in calls.read_text(encoding="utf-8").splitlines()]
        self.outputs = dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())
        self.summary = summary.read_text(encoding="utf-8")
        return proc

    def commands(self):
        return [line for _, line in self.calls]


def slot(name):
    return {"dir": f"full-guide/examples/{name}", "name": name}


class Images(RunCase):
    def test_each_item_gets_its_three_result_files(self):
        proc = self.run_script("images", [slot("a"), slot("b")])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        for i in (0, 1):
            for name in ("image.sarif", "sbom.cdx.json", "trivy-full.json"):
                self.assertTrue((self.tmp / "results" / str(i) / name).is_file(), f"{i}/{name}")
            for key in ("built", "sbom", "full"):
                self.assertEqual(self.outputs[f"{key}_{i}"], "true")
        self.assertIn("Complete Trivy result: image a", self.summary)

    def test_the_commands_are_the_ones_the_matrix_job_ran(self):
        self.run_script("images", [slot("a")])
        build, sarif, sbom, full = [c for c in self.commands() if c.startswith(("docker build", "trivy"))]
        self.assertEqual(build, "docker build --pull -t scan/a:ci full-guide/examples/a")
        for word in ("--format sarif", "--severity CRITICAL,HIGH", "--ignore-unfixed", "--exit-code 0"):
            self.assertIn(word, sarif)
        self.assertIn("--format cyclonedx", sbom)
        self.assertNotIn("--severity", sbom)
        for word in ("--skip-db-update", "--ignorefile /dev/null", "--format json"):
            self.assertIn(word, full)
        for command in (sarif, sbom, full):
            self.assertTrue(command.endswith("scan/a:ci"), command)

    def check_one_failed(self, **env):
        proc = self.run_script("images", [slot("alpha"), slot("broken"), slot("gamma")], **env)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("docker build --pull -t scan/gamma:ci full-guide/examples/gamma", self.commands())
        self.assertIn("FAILED: 1 of 3", proc.stdout)
        self.assertIn("- broken:", proc.stdout)
        self.assertIn("broken", self.summary)
        self.assertEqual(self.outputs.get("full_2"), "true")
        return proc

    def test_a_failed_build_does_not_stop_the_others_and_uploads_nothing(self):
        self.check_one_failed(FAIL_ON="examples/broken")
        self.assertNotIn("built_1", self.outputs)
        self.assertNotIn("full_1", self.outputs)

    def test_a_crash_counts_as_failed(self):
        self.check_one_failed(CRASH_ON="examples/broken")

    def test_a_missing_result_file_counts_as_failed(self):
        self.check_one_failed(SILENT_ON="cyclonedx --output " + str(self.tmp / "results/1"))
        self.assertNotIn("sbom_1", self.outputs)
        self.assertEqual(self.outputs["full_1"], "true")

    def test_a_failed_sarif_scan_still_gives_the_complete_result(self):
        self.check_one_failed(FAIL_ON="sarif --output " + str(self.tmp / "results/1"))
        self.assertEqual(self.outputs["full_1"], "true")


class Loops(RunCase):
    def modules(self, *names):
        for name in names:
            (self.tmp / name).mkdir(parents=True, exist_ok=True)
            (self.tmp / name / "go.mod").write_text("module x\n", encoding="utf-8")

    def test_govulncheck_runs_every_module_in_its_directory(self):
        self.modules("a", "broken", "c")
        proc = self.run_script("govulncheck", ["a", "broken", "c"], FAIL_ON="/broken")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual([Path(cwd).name for cwd, line in self.calls if line.startswith("govulncheck")],
                         ["a", "broken", "c"])
        self.assertIn("FAILED: 1 of 3", proc.stdout)
        self.assertIn("::group::", proc.stdout)

    def test_govulncheck_scans_the_tools_of_a_module_with_no_packages(self):
        self.modules("a", "tools")
        proc = self.run_script("govulncheck", ["a", "tools"], TOOLS_ONLY="/tools")
        self.assertEqual(proc.returncode, 0, proc.stdout)
        self.assertEqual([line for _, line in self.calls if line.startswith("govulncheck")],
                         ["govulncheck ./...", "govulncheck tool"])

    def test_a_failed_go_list_fails_the_module(self):
        self.modules("a", "bad")
        proc = self.run_script("govulncheck", ["a", "bad"], LIST_FAILS_ON="/bad")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("FAILED: 1 of 2", proc.stdout)
        self.assertEqual([line for _, line in self.calls if line.startswith("govulncheck")], ["govulncheck ./..."])

    def test_go_services_vet_and_build_and_skip_a_placeholder(self):
        app = "full-guide/examples/bookstore-platform/app"
        self.modules(f"{app}/search", f"{app}/orders")
        proc = self.run_script("go-services", ["auth", "orders", "search"], FAIL_ON="/orders")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("SKIP", proc.stdout)
        self.assertEqual([(Path(c).name, line) for c, line in self.calls],
                         [("orders", "go vet ./..."), ("search", "go vet ./..."), ("search", "go build ./...")])

    def test_terraform_runs_every_root(self):
        proc = self.run_script("terraform", ["a", "b"], FAIL_ON="-chdir=a fmt")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(self.commands(), ["terraform -chdir=a fmt -recursive -check",
                                           "terraform -chdir=b fmt -recursive -check",
                                           "terraform -chdir=b init -backend=false -input=false -lockfile=readonly",
                                           "terraform -chdir=b validate"])

    def test_an_empty_list_fails(self):
        self.assertEqual(self.run_script("terraform", []).returncode, 1)

    def test_a_tool_that_is_not_installed_fails_each_item(self):
        (self.bin / "terraform").unlink()
        proc = self.run_script("terraform", ["a", "b"], PATH=str(self.bin) + os.pathsep + "/usr/bin")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("FAILED: 2 of 2", proc.stdout)


if __name__ == "__main__":
    unittest.main()
