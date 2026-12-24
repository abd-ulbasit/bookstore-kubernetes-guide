"""Tests for .github/scripts/ci_run.py, which runs every item of one shard.

The tools are stand-ins on PATH. Each records its arguments, writes the file it
was asked for, and fails when FAIL_ON names a word in its arguments. The
govulncheck stand-in also reads its module directory: `plain.exit` and
`json.exit` hold exit codes, `plain.out` and `json.out` what it prints, and
`plain.crash` or `json.crash` kills it.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import timedelta
from pathlib import Path
from unittest import mock

from test_scanner_registry import TODAY, entry, registry_text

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
if name == "govulncheck":
    kind = "json" if args[:2] == ["-format", "json"] else "plain"
    if os.path.exists(kind + ".crash"):
        os.kill(os.getpid(), signal.SIGKILL)
    if os.path.exists(kind + ".out"):
        sys.stdout.write(open(kind + ".out").read())
    if os.path.exists(kind + ".exit"):
        sys.exit(int(open(kind + ".exit").read()))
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


MODULE = "full-guide/examples/plugin"
OTHER = "full-guide/examples/other"
STATEMENT = "the program holds no kubelet"


def stream(*findings, level="symbol"):
    """A govulncheck JSON stream: its config, then one message per finding."""
    messages = [{"config": {"protocol_version": "v1.0.0", "scan_level": level}},
                {"progress": {"message": "Scanning"}}, {"osv": {"id": "GO-2025-1"}}]
    messages += [{"finding": finding} for finding in findings]
    return "".join(json.dumps(message, indent=2) + "\n" for message in messages)


def called(ident):
    """A finding whose trace reaches a symbol, which is what fails text mode."""
    return {"osv": ident, "trace": [{"module": "m", "package": "m/p", "function": "F"},
                                    {"module": "x", "package": "x", "function": "main"}]}


def required(ident):
    return {"osv": ident, "trace": [{"module": "m", "package": "m/p"}]}


def listing(*idents):
    """What govulncheck's text mode prints for its called findings (v1.9.0)."""
    body = "".join(f"Vulnerability #{n}: {ident}\n    Some summary.\n\n" for n, ident in enumerate(idents, 1))
    return "=== Symbol Results ===\n\n" + (body or "No vulnerabilities found.\n\n")


def accept(ident="GO-2025-1", paths=(MODULE,), **over):
    return entry(ident, paths, over.pop("statement", STATEMENT), section="vulnerabilities", **over)


class Govulncheck(RunCase):
    """A module that the registry names: the verdict comes from the JSON."""

    def setUp(self):
        super().setUp()
        for name in (MODULE, OTHER):
            (self.tmp / name).mkdir(parents=True)
            (self.tmp / name / "go.mod").write_text("module x\n", encoding="utf-8")
        self.registry(accept())
        self.tool(json_out=stream(called("GO-2025-1")), plain=3, listed=("GO-2025-1",))

    def registry(self, *entries):
        (self.tmp / ".trivyignore.yaml").write_text(registry_text(*entries), encoding="utf-8")

    def tool(self, json_out=None, plain=None, json_exit=None, module=MODULE, listed=None):
        """`listed` is what the plain run's text names; `json_out` is the other run."""
        text = None if listed is None else listing(*listed)
        for name, value in (("json.out", json_out), ("plain.exit", plain), ("json.exit", json_exit),
                            ("plain.out", text)):
            if value is not None:
                (self.tmp / module / name).write_text(str(value), encoding="utf-8")

    def scan(self, *modules, **env):
        return self.run_script("govulncheck", list(modules or [MODULE]), **env)

    def scans(self):
        return [line for _, line in self.calls if line.startswith("govulncheck")]

    def fails(self, *words):
        proc = self.scan()
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        for word in words:
            self.assertIn(word, proc.stdout)
        return proc

    def passes(self):
        proc = self.scan()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        return proc

    def test_an_accepted_called_finding_passes_and_is_printed_with_its_reason_and_date(self):
        proc = self.passes()
        line = f"ACCEPTED GO-2025-1 in {MODULE} until {TODAY + timedelta(days=200)}: {STATEMENT}"
        self.assertIn(line, proc.stdout)
        self.assertIn(line, self.summary)
        self.assertEqual(self.scans(), ["govulncheck ./...", "govulncheck -format json ./..."])

    def test_a_module_with_no_entry_is_scanned_as_before(self):
        self.tool(module=OTHER, json_out=stream(), plain=3)
        proc = self.scan(OTHER)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertEqual(self.scans(), ["govulncheck ./..."])
        self.assertRegex(proc.stdout, r"govulncheck \./\.\.\. exited with 3")

    def test_a_judged_module_of_tools_only_is_scanned_the_same_way_twice(self):
        self.scan(TOOLS_ONLY=MODULE)
        self.assertEqual(self.scans(), ["govulncheck tool", "govulncheck -format json tool"])

    def test_an_entry_covers_the_module_it_names_and_no_other(self):
        self.tool(module=OTHER, plain=3)
        proc = self.scan(MODULE, OTHER)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertIn("FAILED: 1 of 2", proc.stdout)
        self.assertIn(f"- {OTHER}:", proc.stdout)

    def test_an_entry_does_not_cover_a_module_nested_inside_the_one_it_names(self):
        nested = f"{MODULE}/tools"
        (self.tmp / nested).mkdir()
        (self.tmp / nested / "go.mod").write_text("module y\n", encoding="utf-8")
        self.tool(module=nested, json_out=stream(called("GO-2025-1")), plain=3)
        proc = self.scan(nested)
        self.assertEqual(proc.returncode, 1, proc.stdout)
        self.assertEqual(self.scans(), ["govulncheck ./..."])

    def test_a_called_finding_that_is_not_accepted_fails(self):
        self.tool(json_out=stream(called("GO-2025-1"), called("GO-2026-9")), listed=("GO-2025-1", "GO-2026-9"))
        self.fails("called and not accepted for this module: GO-2026-9", "ACCEPTED GO-2025-1")

    def test_a_finding_that_reaches_no_symbol_does_not_fail(self):
        self.tool(json_out=stream(called("GO-2025-1"), required("GO-2026-9")))
        self.passes()

    def test_a_finding_is_called_if_any_of_its_traces_reaches_a_symbol(self):
        self.tool(json_out=stream(required("GO-2025-1"), called("GO-2025-1")))
        self.passes()

    def test_an_accepted_id_that_is_no_longer_called_fails(self):
        self.registry(accept(), accept("GO-2025-2"))
        self.tool(json_out=stream(called("GO-2025-1"), required("GO-2025-2")))
        self.fails("GO-2025-2 no longer reported: remove the entry")

    def test_an_accepted_id_fails_even_when_the_module_is_now_clean(self):
        self.tool(json_out=stream(), plain=0, listed=())
        self.fails("GO-2025-1 no longer reported: remove the entry")

    def test_a_failed_plain_run_with_no_called_finding_in_the_json_fails(self):
        self.tool(json_out=stream(), plain=3, listed=())
        self.fails("govulncheck reports findings, but its JSON holds no called one")

    def test_two_runs_that_name_different_findings_fail(self):
        cases = {
            "the plain run has another": (("GO-2026-9",), stream(called("GO-2025-1"))),
            "the plain run has more": (("GO-2025-1", "GO-2026-9"), stream(called("GO-2025-1"))),
            "the plain run has fewer": ((), stream(called("GO-2025-1"))),
        }
        for name, (listed, output) in cases.items():
            with self.subTest(name):
                self.tool(json_out=output, listed=listed)
                self.fails("the two govulncheck runs disagree")

    def test_the_plain_run_output_is_still_shown(self):
        self.assertIn("Vulnerability #1: GO-2025-1\n", self.passes().stdout)

    def granted_nothing(self, why, **over):
        self.registry(accept(**over))
        self.fails("this registry entry grants nothing", why, "exited with 3")
        self.assertEqual(self.scans(), ["govulncheck ./..."])

    def test_an_expired_entry_grants_nothing(self):
        self.granted_nothing("expired", expired_at=TODAY - timedelta(days=1))

    def test_an_entry_with_no_statement_grants_nothing(self):
        self.granted_nothing("statement is missing", statement="")

    def test_an_entry_that_also_names_something_else_grants_nothing(self):
        self.granted_nothing("is not a Go module directory", paths=(MODULE, "full-guide/examples/*"))

    def test_a_glob_or_a_parent_directory_is_not_this_module(self):
        for path in ("full-guide/examples/*", "full-guide/examples/**", "full-guide/examples", f"{MODULE}/go.mod"):
            with self.subTest(path=path):
                self.registry(accept(paths=(path,)))
                self.fails("exited with 3")
                self.assertEqual(self.scans(), ["govulncheck ./..."])

    def test_only_a_go_id_under_vulnerabilities_accepts(self):
        for item in (accept("CVE-2025-1"), entry("GO-2025-1", (MODULE,))):
            with self.subTest(item=item["body"]["id"], section=item["section"]):
                self.registry(item)
                self.fails("exited with 3")
                self.assertEqual(self.scans(), ["govulncheck ./..."])

    def test_a_registry_that_cannot_be_read_fails(self):
        (self.tmp / ".trivyignore.yaml").write_text("vulnerabilities: [", encoding="utf-8")
        self.tool(plain=0)
        self.fails("not valid YAML")
        self.assertEqual(self.scans(), [])

    def test_output_that_cannot_be_parsed_fails(self):
        good = stream(called("GO-2025-1"))
        broken = {
            "nothing": "",
            "text": "panic: runtime error",
            "cut off": good[:-20],
            "text after": good + "fatal error",
            "no config first": json.dumps({"finding": called("GO-2025-1")}),
            "not an object": good + "[1]",
            "a finding with no id": good + json.dumps({"finding": {**called("x"), "osv": ""}}),
            "a finding with no trace": good + json.dumps({"finding": {"osv": "GO-2026-9", "trace": []}}),
            "a finding with no osv key": good + json.dumps({"finding": {"trace": [{}]}}),
            "a trace of strings": good + json.dumps({"finding": {"osv": "GO-2026-9", "trace": ["f"]}}),
        }
        for name, output in broken.items():
            with self.subTest(name):
                self.tool(json_out=output)
                self.fails("cannot read govulncheck's JSON")

    def test_a_scan_that_is_not_at_symbol_level_fails(self):
        for level in ("module", "package"):
            with self.subTest(level):
                self.tool(json_out=stream(called("GO-2025-1"), level=level))
                self.fails("not symbol")

    def test_an_exit_code_other_than_ok_or_findings_fails(self):
        for plain, json_exit in ((1, 0), (2, 0), (3, 1), (3, 3)):
            with self.subTest(plain=plain, json_exit=json_exit):
                self.tool(plain=plain, json_exit=json_exit)
                self.fails(f"exited with {plain if plain in (1, 2) else json_exit}")

    def test_a_crash_of_either_run_fails(self):
        for kind in ("plain", "json"):
            with self.subTest(kind):
                marker = self.tmp / MODULE / f"{kind}.crash"
                marker.touch()
                self.fails("exited with -9")
                marker.unlink()

    def test_a_run_that_times_out_fails(self):
        sys.path.insert(0, str(SCRIPT.parent))
        self.addCleanup(sys.path.remove, str(SCRIPT.parent))
        import ci_run

        with mock.patch.object(ci_run, "TIMEOUT", 0.2), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(ci_run.Failed, "TimeoutExpired"):
                ci_run.run("sleep", "5")


if __name__ == "__main__":
    unittest.main()
