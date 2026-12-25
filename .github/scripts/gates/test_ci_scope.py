"""Tests for .github/scripts/ci_scope.py, which decides what a draft runs.

    python -m unittest discover -s .github/scripts/gates

The last two classes read the repository itself: a new directory or a new
pull request job that the table does not know fails here.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

HERE = Path(__file__).resolve()
REPO = HERE.parents[3]
SCRIPT = HERE.parents[1] / "ci_scope.py"
sys.path.insert(0, str(SCRIPT.parent))
sys.path.insert(0, str(HERE.parent))

import ci_scope as cs  # noqa: E402
import ci_shard  # noqa: E402
import runtime_gate  # noqa: E402

EXAMPLES = "full-guide/examples"
BOOKSTORE = f"{EXAMPLES}/bookstore"
PLATFORM = f"{EXAMPLES}/bookstore-platform"
FLAGS = ("gates", "helm", "kustomize", "controls", "gauntlet")
LISTS = ("pipeline", "images", "runtime", "go_services", "terraform", "labs")
# 01.06 builds no Bookstore image and applies no Bookstore manifest.
BOOKSTORE_LABS = ["00.07", "00.08", "01.01", "01.02", "01.03", "01.04", "01.05", "01.07", "01.08",
                  "02.01", "02.02", "02.03", "02.04", "02.05", "02.06",
                  "03.01", "03.02", "03.03", "03.04", "03.05",
                  "04.02",
                  "05.01", "05.10",
                  "06.01", "06.02", "06.03", "06.04", "06.05", "06.06",
                  "07.01", "07.02", "07.05",
                  "08.02", "08.03", "08.04", "08.05", "09.01"]


def decide(*paths):
    return cs.decide(list(paths))


class ScopeCase(unittest.TestCase):
    """The two assertions, shared."""

    def assertOnly(self, outputs, **expected):
        """Every output is off or empty except the ones named."""
        self.assertFalse(outputs.full, outputs.reason)
        for flag in FLAGS:
            self.assertEqual(outputs.values[flag], expected.get(flag, False), flag)
        for name in LISTS:
            self.assertEqual(outputs.values[name], expected.get(name, []), name)

    def assertEverything(self, outputs):
        self.assertTrue(outputs.full)
        for flag in FLAGS:
            self.assertIs(outputs.values[flag], True, flag)
        for name in LISTS:
            self.assertEqual(outputs.values[name], list(cs.MATRICES[name]), name)
        self.assertEqual(outputs.changed_dirs, "all")


class Rules(ScopeCase):
    def test_chapter_text_runs_the_manifest_gates_only(self):
        self.assertOnly(decide("full-guide/05-security/04-secrets-and-cluster-hardening.md"), gates=True)

    def test_documents_outside_the_guide_run_nothing_scoped(self):
        self.assertOnly(decide("README.md", "CHANGELOG.md", "docs/adr/README.md", "mkdocs.yml",
                               "requirements.txt", "full-guide/stylesheets/extra.css",
                               "full-guide/javascripts/diagrams.js", "tools/diagrams/lib/flow.mjs"))

    def test_the_search_and_menu_tools_run_nothing_scoped(self):
        self.assertOnly(decide("tools/reader/hook.py", "tools/reader/test/search.test.mjs",
                               "tools/reader/package-lock.json"))

    def test_the_short_view_of_chapters_runs_nothing_scoped(self):
        self.assertOnly(decide("tools/essentials/view.py", "tools/essentials/data/02.json",
                               "tools/essentials/test/browser.test.mjs", "full-guide/javascripts/essentials.js",
                               "full-guide/stylesheets/essentials.css"))

    def test_registries_and_gate_lists_run_the_manifest_gates(self):
        for path in (".trivyignore.yaml", "security/namespace-exceptions.yaml",
                     ".github/security-gates-enforced.txt", ".github/security-gates-report-only.txt"):
            with self.subTest(path=path):
                self.assertOnly(decide(path), gates=True)

    def test_one_platform_service(self):
        out = decide(f"{PLATFORM}/app/search/main.go")
        self.assertOnly(out, gates=True, go_services=["search"])
        self.assertIn(f"{PLATFORM}/app/search", out.changed_dirs)

    def test_one_bookstore_service_runs_the_whole_runtime_gate(self):
        self.assertOnly(decide(f"{BOOKSTORE}/app/orders/main.go"), gates=True, pipeline=["catalog", "orders"],
                        images=list(cs.SERVICES), runtime=list(cs.VARIANTS), labs=BOOKSTORE_LABS)

    def test_the_gauntlet_app_is_compiled_when_it_or_the_orders_service_changes(self):
        labs = f"{EXAMPLES}/security-lab/labs/g-gauntlet"
        for path in (f"{labs}/app/app_gauntlet.go", f"{labs}/app/depot/main.go", f"{labs}/app/assemble.sh",
                     f"{labs}/app-base.sh"):
            self.assertOnly(decide(path), gates=True, gauntlet=True)
        self.assertOnly(decide(f"{EXAMPLES}/services/orders/main.go"), gates=True, gauntlet=True)
        self.assertOnly(decide(f"{EXAMPLES}/services/consumer/main.go"), gates=True)
        job = (REPO / ".github/workflows/example-trees-check.yml").read_text(encoding="utf-8")
        self.assertIn("needs.scope.outputs.go_services != '[]' || needs.scope.outputs.gauntlet == 'true'", job)
        self.assertIn("g-gauntlet/app/assemble.sh", job)

    def test_raw_manifests(self):
        self.assertOnly(decide(f"{BOOKSTORE}/raw-manifests/10-x.yaml"), gates=True,
                        runtime=["raw"], images=list(cs.SERVICES), labs=sorted(BOOKSTORE_LABS + ["05.02"]))

    def test_the_priority_classes_also_prove_the_lab_that_only_applies_them(self):
        self.assertEqual(decide(f"{BOOKSTORE}/raw-manifests/35-priorityclasses.yaml").values["labs"],
                         sorted(BOOKSTORE_LABS + ["04.03", "05.02"]))

    def test_a_chapter_proves_its_lab_and_the_labs_that_start_from_it(self):
        for path, labs in {
                "full-guide/00-foundations/07-local-cluster-setup.md": ["00.07"],
                "full-guide/01-core-workloads/03-resources-and-qos.md": ["01.03", "01.05", "01.07", "01.08"],
                "full-guide/01-core-workloads/06-daemonsets.md": ["01.06"],
                "full-guide/02-networking/02-services.md": ["02.02", "02.03", "02.04", "02.05", "02.06",
                                                            "03.01", "03.02", "03.03", "03.04", "03.05"],
                "full-guide/02-networking/06-network-policies.md": ["02.06"],
                "full-guide/02-networking/07-service-data-path.md": ["02.07"],
                # Other labs run blocks of this chapter, without starting from it.
                "full-guide/06-production-readiness/04-autoscaling.md": ["06.04", "06.06", "09.01"],
                "full-guide/06-production-readiness/06-capacity-and-cost.md": ["06.04", "06.06"]}.items():
            with self.subTest(path=path):
                self.assertOnly(decide(path), gates=True, labs=labs)

    def test_the_argo_files_prove_the_labs_that_apply_them(self):
        for path, labs in ((f"{BOOKSTORE}/argocd/00-appproject.yaml", ["07.04"]),
                           (f"{BOOKSTORE}/argocd/rollouts/catalog-rollout.yaml", ["07.04", "07.05"])):
            self.assertEqual(decide(path).values["labs"], labs)

    def test_the_operator_files_prove_the_labs_that_apply_them(self):
        for name, lab in (("second-tenant.yaml", "08.04"), ("cnpg-cluster.yaml", "08.05"),
                          ("cnpg-networkpolicy.yaml", "08.05")):
            with self.subTest(name=name):
                self.assertIn(lab, decide(f"{BOOKSTORE}/operators/{name}").values["labs"])

    def test_lab_files_prove_every_lab_and_their_page_none(self):
        self.assertOnly(decide(f"{EXAMPLES}/labs/lab.py"), gates=True, labs=list(cs.LABS))
        self.assertOnly(decide(f"{EXAMPLES}/labs/README.md"), gates=True)
        self.assertOnly(decide(f"{EXAMPLES}/security-lab/labs/02-08.sh"), gates=True, labs=["02.08"])
        self.assertOnly(decide(f"{EXAMPLES}/security-lab/labs/03-06.sh"), gates=True, labs=["03.06"])

    def test_helm(self):
        self.assertOnly(decide(f"{BOOKSTORE}/helm/bookstore/values.yaml"), gates=True, helm=True,
                        runtime=["helm"], images=list(cs.SERVICES), labs=["07.01"])

    def test_kustomize_also_runs_the_repo_wide_pipeline_leg(self):
        self.assertOnly(decide(f"{BOOKSTORE}/kustomize/base/a.yaml"), gates=True, kustomize=True,
                        runtime=["kustomize-dev", "kustomize-staging", "kustomize-prod"],
                        images=list(cs.SERVICES), pipeline=["catalog"], labs=["05.10", "07.02", "09.01"])

    def test_kind_config_runs_every_runtime_variant(self):
        self.assertOnly(decide(f"{EXAMPLES}/security-lab/kind/cluster-restricted-default.yaml"), gates=True,
                        runtime=list(cs.VARIANTS), images=list(cs.SERVICES), labs=list(cs.LABS))

    def test_pipeline_scripts_run_every_leg_and_every_control(self):
        self.assertOnly(decide(f"{BOOKSTORE}/ci/scan.sh"), gates=True, controls=True, pipeline=list(cs.SERVICES))

    def test_policy_runs_the_controls_and_the_repo_wide_leg(self):
        self.assertOnly(decide(f"{BOOKSTORE}/policy/a.rego"), gates=True, controls=True, pipeline=["catalog"])

    def test_terraform_tree(self):
        self.assertOnly(decide(f"{EXAMPLES}/gke/terraform/main.tf"), gates=True,
                        terraform=[f"{EXAMPLES}/gke/terraform"])

    def test_a_nested_terraform_tree_keeps_its_parent_which_formats_it(self):
        out = decide(f"{PLATFORM}/terraform/multi-region/main.tf")
        self.assertEqual(out.values["terraform"], [f"{PLATFORM}/terraform", f"{PLATFORM}/terraform/multi-region"])

    def test_images_and_modules_elsewhere(self):
        out = decide(f"{EXAMPLES}/services/postgres-plans/Dockerfile")
        self.assertOnly(out, gates=True)
        self.assertEqual(cs.keep([f"{EXAMPLES}/services/postgres-plans", f"{EXAMPLES}/partition-lab"], out.changed_dirs),
                         [f"{EXAMPLES}/services/postgres-plans"])

    def test_keep_all(self):
        self.assertEqual(cs.keep(["a", "b"], "all"), ["a", "b"])

    def test_rules_add_up_over_files(self):
        out = decide(f"{PLATFORM}/app/auth/README.md", f"{PLATFORM}/app/search/main.go", "README.md")
        self.assertEqual(out.values["go_services"], ["auth", "search"])


class FailOpen(ScopeCase):
    def test_unknown_paths(self):
        for path in ("newfile", ".gitleaks.toml", "tools/x.py", f"{EXAMPLES}/brand-new/a.yaml",
                     f"{BOOKSTORE}/app/newsvc/main.go", f"{PLATFORM}/app/newsvc/main.go"):
            with self.subTest(path=path):
                self.assertEverything(decide("README.md", path))

    def test_workflows_scripts_and_makefile(self):
        for path in (".github/workflows/docs.yml", ".github/scripts/trivy-counts.py",
                     ".github/scripts/ci_scope.py", ".github/scripts/gates/static_gate.py", "Makefile"):
            with self.subTest(path=path):
                self.assertEverything(decide(path))

    def test_empty_diff(self):
        self.assertEverything(decide())


class Events(ScopeCase):
    ENV = {"EVENT_NAME": "pull_request", "PR_DRAFT": "true", "BASE_SHA": "b", "HEAD_SHA": "h"}

    def outputs(self, diff=lambda base, head: ["README.md"], **env):
        return cs.from_event({**self.ENV, **env}, diff)

    def test_draft_is_scoped(self):
        self.assertOnly(self.outputs())

    def test_ready_pull_request(self):
        self.assertEverything(self.outputs(PR_DRAFT="false"))

    def test_push_schedule_and_dispatch(self):
        for event in ("push", "schedule", "workflow_dispatch", ""):
            with self.subTest(event=event):
                self.assertEverything(self.outputs(EVENT_NAME=event, PR_DRAFT=""))

    def test_diff_that_cannot_be_computed(self):
        def broken(base, head):
            raise subprocess.CalledProcessError(128, "git")
        self.assertEverything(self.outputs(diff=broken))
        self.assertEverything(self.outputs(BASE_SHA=""))


class NamedChapters(ScopeCase):
    """The `chapters` input of a manual run of lab-commands."""

    def outputs(self, chapters, event="workflow_dispatch", **env):
        return cs.from_event({"EVENT_NAME": event, "CHAPTERS": chapters, **env}, lambda base, head: ["README.md"])

    def test_only_the_named_labs_once_each_and_in_order(self):
        out = self.outputs("  02.07 02.01\n02.07 ")
        self.assertEqual(out.values["labs"], ["02.01", "02.07"])
        self.assertFalse(out.full)
        self.assertEqual(cs.summary("lab-commands", out, draft=False),
                         "Manual run of the named chapters only: 02.01, 02.07.")

    def test_empty_means_all(self):
        for chapters in ("", "  "):
            with self.subTest(chapters=chapters):
                self.assertEverything(self.outputs(chapters))

    def test_an_unknown_name_is_an_error_even_beside_a_known_one(self):
        for chapters in ("99.99", "02.01 02.99", "02.01,02.07", "all", "$(id)"):
            with self.subTest(chapters=chapters), self.assertRaises(ValueError):
                self.outputs(chapters)

    def test_a_pull_request_does_not_read_it(self):
        self.assertEverything(self.outputs("02.07", event="pull_request", PR_DRAFT="false"))
        self.assertOnly(self.outputs("99.99", event="pull_request", PR_DRAFT="true", BASE_SHA="b", HEAD_SHA="h"))


class GitDiff(ScopeCase):
    """The real `git diff`, so that renames and deletions are seen."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.git("init", "-q")
        self.put(f"{PLATFORM}/app/search/main.go", "package main\n// a file long enough to be seen as a rename\n")
        self.put(f"{PLATFORM}/app/auth/README.md", "auth\n")
        self.base = self.commit()

    def git(self, *args):
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
               "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t"}
        return subprocess.run(["git", "-C", str(self.root), *args], env=env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def put(self, path, text):
        (self.root / path).parent.mkdir(parents=True, exist_ok=True)
        (self.root / path).write_text(text, encoding="utf-8")

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "x")
        return self.git("rev-parse", "HEAD")

    def changed(self):
        return cs.changed_files(self.base, self.commit(), cwd=self.root)

    def test_rename_out_of_a_directory_counts_both_sides(self):
        (self.root / "docs").mkdir()
        self.git("mv", f"{PLATFORM}/app/search/main.go", "docs/main.go")
        files = self.changed()
        self.assertEqual(sorted(files), ["docs/main.go", f"{PLATFORM}/app/search/main.go"])
        self.assertEqual(cs.decide(files).values["go_services"], ["search"])

    def test_deletion(self):
        self.git("rm", "-q", f"{PLATFORM}/app/auth/README.md")
        files = self.changed()
        self.assertEqual(files, [f"{PLATFORM}/app/auth/README.md"])
        self.assertEqual(cs.decide(files).values["go_services"], ["auth"])

    def test_unknown_commit_raises(self):
        with self.assertRaises(subprocess.CalledProcessError):
            cs.changed_files("0" * 40, self.base, cwd=self.root)


class Command(unittest.TestCase):
    def run_script(self, *args, stdin="", **env):
        with tempfile.TemporaryDirectory() as tmp:
            out, summary = Path(tmp, "out"), Path(tmp, "summary")
            proc = subprocess.run([sys.executable, str(SCRIPT), *args], input=stdin, capture_output=True, text=True,
                                  check=True, cwd=tmp,
                                  env={**os.environ, "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(summary), **env})
            read = lambda p: p.read_text(encoding="utf-8") if p.exists() else ""  # noqa: E731
            return proc.stdout, dict(line.split("=", 1) for line in read(out).splitlines()), read(summary)

    def test_outputs_and_summary_for_a_draft_outside_a_repository(self):
        # No repository here, so the diff fails and everything runs.
        _, out, summary = self.run_script("decide", "security-gates", EVENT_NAME="pull_request", PR_DRAFT="true",
                                          BASE_SHA="a" * 40, HEAD_SHA="b" * 40)
        self.assertEqual(out["full"], "true")
        self.assertEqual(out["gates"], "true")
        self.assertEqual(json.loads(out["runtime"]), list(cs.VARIANTS))
        self.assertEqual(out["changed_dirs"], "all")
        self.assertIn("everything runs", summary)

    def test_named_chapters_become_the_matrix(self):
        _, out, summary = self.run_script("decide", "lab-commands", EVENT_NAME="workflow_dispatch", CHAPTERS="02.07")
        self.assertEqual(json.loads(out["labs"]), ["02.07"])
        self.assertIn("02.07", summary)

    def test_an_unknown_chapter_fails_and_writes_no_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp, "out")
            proc = subprocess.run([sys.executable, str(SCRIPT), "decide", "lab-commands"], capture_output=True,
                                  text=True, cwd=tmp, env={**os.environ, "GITHUB_OUTPUT": str(out),
                                                           "EVENT_NAME": "workflow_dispatch",
                                                           "CHAPTERS": "02.07 99.99"})
            self.assertEqual(proc.returncode, 1)
            self.assertIn("'99.99'", proc.stderr)
            self.assertFalse(out.exists())

    def test_summary_names_what_a_draft_skipped(self):
        text = cs.summary("example-trees-check", cs.decide(["README.md"]), draft=True)
        self.assertIn("draft: these checks were skipped, the full set runs when the pull request is marked ready", text)
        for name in ("helm-lint", "helm-template-count", "kustomize-counts", "terraform-fmt-validate",
                     "go-services"):
            self.assertIn(name, text)

    def test_keep_prints_the_kept_and_names_the_skipped(self):
        stdout, _, summary = self.run_script("keep", stdin="a/x\na/y\n", CHANGED_DIRS='["a", "a/x"]')
        self.assertEqual(stdout.split(), ["a/x"])
        self.assertIn("a/y", summary)
        stdout, _, _ = self.run_script("keep", stdin="a/x\n", CHANGED_DIRS="")
        self.assertEqual(stdout.split(), ["a/x"])


class TableKnowsTheTree(unittest.TestCase):
    """A new directory cannot be forgotten."""

    def dirs(self, path):
        return sorted(p.name for p in (REPO / path).iterdir() if p.is_dir() and not p.name.startswith("."))

    def test_every_top_level_example_directory(self):
        self.assertEqual(self.dirs(EXAMPLES), sorted(cs.EXAMPLE_DIRS))

    def test_every_service(self):
        self.assertEqual(self.dirs(f"{BOOKSTORE}/app"), sorted(cs.SERVICES))
        self.assertEqual(self.dirs(f"{PLATFORM}/app"), sorted(cs.GO_SERVICES))

    def test_every_runtime_variant(self):
        self.assertEqual(tuple(cs.VARIANTS), tuple(runtime_gate.VARIANTS))

    def test_every_terraform_root(self):
        roots = {p.parent.relative_to(REPO).as_posix() for p in (REPO / EXAMPLES).rglob(".terraform.lock.hcl")}
        roots = {r for r in roots if "/.terraform/" not in r}
        self.assertEqual(roots, set(cs.TERRAFORM) | set(cs.TERRAFORM_NOT_IN_CI))
        for tree in cs.TERRAFORM:
            self.assertTrue((REPO / tree).is_dir(), tree)


class WorkflowsAreCovered(unittest.TestCase):
    """Every pull request job is scoped, or named as one that always runs."""

    @classmethod
    def setUpClass(cls):
        cls.workflows = {}
        for path in sorted((REPO / ".github/workflows").glob("*.yml")):
            data = yaml.safe_load(path.read_text(encoding="utf-8"))
            # YAML 1.1 reads the key `on` as true.
            triggers = data.get("on", data.get(True)) or {}
            if "pull_request" in triggers:
                cls.workflows[path.stem] = data

    def jobs(self):
        for workflow, data in self.workflows.items():
            for job, body in data["jobs"].items():
                yield workflow, job, body

    def test_every_job_is_in_exactly_one_list(self):
        found = {(w, j) for w, j, _ in self.jobs()}
        listed = [*cs.SCOPED, *cs.ALWAYS, *cs.NOT_ON_PULL_REQUESTS]
        self.assertEqual(len(listed), len(set(listed)))
        self.assertEqual(found, set(listed))

    def test_scoped_jobs_read_the_scope(self):
        for workflow, job, body in self.jobs():
            output = cs.SCOPED.get((workflow, job))
            if output is None:
                continue
            with self.subTest(job=f"{workflow}/{job}"):
                needs = body.get("needs", [])
                needs = [needs] if isinstance(needs, str) else needs
                text = json.dumps(body)
                outputs = output if isinstance(output, tuple) else (output,)
                # The discovered directories reach a job as its shards.
                if output == "changed_dirs":
                    outputs = ({"image-scan": "image_shards", "govulncheck": "go_shards"}[job],)
                direct = "scope" in needs and all(f"needs.scope.outputs.{o}" in text for o in outputs)
                # Or it is skipped with a job it needs, or filtered by one.
                chained = any(cs.SCOPED.get((workflow, n)) == output for n in needs)
                self.assertTrue(direct or chained)

    def test_lists_come_from_the_scope_and_skip_when_empty(self):
        # A list is a matrix, or ITEMS for one job that loops over it. The image
        # list is all four or none, so that job only has to skip.
        for workflow, job, body in self.jobs():
            output = cs.SCOPED.get((workflow, job))
            if output in cs.MATRICES:
                with self.subTest(job=f"{workflow}/{job}"):
                    if "strategy" in body:
                        self.assertIn(f"fromJSON(needs.scope.outputs.{output})",
                                      json.dumps(body["strategy"]["matrix"]))
                    elif output != "images":
                        items = [s.get("env", {}).get("ITEMS") for s in body["steps"]]
                        self.assertIn(f"${{{{ needs.scope.outputs.{output} }}}}", items)
                    self.assertIn(f"needs.scope.outputs.{output} != '[]'", body["if"])

    def test_sharded_jobs_skip_when_empty(self):
        jobs = self.workflows["security-scan"]["jobs"]
        for job, output in (("image-scan", "image_shards"), ("govulncheck", "go_shards")):
            self.assertIn(f"fromJSON(needs.scope.outputs.{output})", jobs[job]["strategy"]["matrix"]["include"])
            self.assertIn(f"needs.scope.outputs.{output} != '[]'", jobs[job]["if"])
            self.assertIs(jobs[job]["strategy"]["fail-fast"], False)

    def test_a_change_to_a_lab_chapter_starts_the_workflow(self):
        # A Part that gets its first lab file needs a line under `paths`.
        data = self.workflows["lab-commands"]
        paths = data.get("on", data.get(True))["pull_request"]["paths"]
        for lab, options in cs.LABS.items():
            with self.subTest(lab=lab):
                self.assertIn(f"full-guide/{options['chapter'].split('/')[0]}/**", paths)

    def test_the_chapters_input_reaches_the_scope_through_the_environment_only(self):
        data = self.workflows["lab-commands"]
        inputs = data.get("on", data.get(True))["workflow_dispatch"]["inputs"]
        self.assertEqual((inputs["chapters"]["required"], inputs["chapters"]["default"]), (False, ""))
        steps = [step for job in data["jobs"].values() for step in job["steps"]]
        decide_step = next(s for s in data["jobs"]["scope"]["steps"] if s.get("id") == "decide")
        self.assertEqual(decide_step["env"]["CHAPTERS"], "${{ inputs.chapters }}")
        for step in steps:
            self.assertNotIn("inputs.", step.get("run", ""))

    def test_the_parts_that_are_getting_labs_start_the_workflow(self):
        data = self.workflows["lab-commands"]
        paths = data.get("on", data.get(True))["pull_request"]["paths"]
        for part in ("00-foundations", "01-core-workloads", "02-networking", "03-config-and-storage",
                     "04-scheduling", "05-security", "06-production-readiness", "07-delivery",
                     "08-day-2-operations", "09-end-to-end-bookstore"):
            with self.subTest(part=part):
                self.assertTrue((REPO / "full-guide" / part).is_dir())
                self.assertIn(f"full-guide/{part}/**", paths)

    def test_discovery_goes_through_the_draft_filter(self):
        steps = self.workflows["security-scan"]["jobs"]["scope"]["steps"]
        for step, kind in (("images", "images"), ("modules", "govulncheck")):
            run = next(s["run"] for s in steps if s.get("id") == step)
            self.assertRegex(run, rf"ci_scope\.py keep[\s\\]*\| python3 \.github/scripts/ci_shard\.py {kind}")
            self.assertIn("exit 1", run)

    def test_every_place_in_a_shard_is_uploaded(self):
        job = self.workflows["security-scan"]["jobs"]["image-scan"]
        uploads = [s for s in job["steps"] if "upload-" in s.get("uses", "")]
        self.assertEqual(len(uploads), 3 * ci_shard.SLOTS)
        for slot in range(ci_shard.SLOTS):
            sarif, full, sbom = uploads[slot], uploads[ci_shard.SLOTS + slot], uploads[2 * ci_shard.SLOTS + slot]
            self.assertEqual(sarif["with"], {
                "sarif_file": f"${{{{ runner.temp }}}}/scan/{slot}/image.sarif",
                "category": f"${{{{ matrix.slots[{slot}].category }}}}",
                "matrix": f"${{{{ toJSON(matrix.slots[{slot}].env) }}}}"})
            self.assertEqual(sarif["if"], f"always() && steps.scan.outputs.sarif_{slot} == 'true'")
            for step, prefix, key, name in ((full, "trivy-full-image", "full", "trivy-full.json"),
                                            (sbom, "sbom", "sbom", "sbom.cdx.json")):
                self.assertEqual(step["with"]["name"], f"{prefix}-${{{{ matrix.slots[{slot}].name }}}}")
                self.assertEqual(step["with"]["path"], f"${{{{ runner.temp }}}}/scan/{slot}/{name}")
                self.assertEqual(step["with"]["if-no-files-found"], "error")
                self.assertIn(f"steps.scan.outputs.{key}_{slot} == 'true'", step["if"])

    def test_every_bookstore_image_is_uploaded(self):
        steps = self.workflows["security-gates"]["jobs"]["images"]["steps"]
        names = [s["with"]["name"] for s in steps if "upload-artifact" in s.get("uses", "")]
        self.assertEqual(names, [f"runtime-image-{s}" for s in cs.SERVICES])
        builds = [s for s in steps if "build-push-action" in s.get("uses", "")]
        self.assertEqual([s["with"]["context"].rsplit("/", 1)[1] for s in builds], list(cs.SERVICES))
        for service, step in zip(cs.SERVICES, builds):
            # One failed build does not stop the next.
            self.assertIn("!cancelled()", step["if"])
            self.assertEqual(step["id"], f"build-{service}")

    def test_the_summary_waits_for_every_scan_job(self):
        jobs = self.workflows["security-scan"]["jobs"]
        everything = set(jobs) - {"scan-summary", "rolling-failure-issue"}
        for job in ("scan-summary", "rolling-failure-issue"):
            self.assertEqual(set(jobs[job]["needs"]), everything, job)
        self.assertEqual(jobs["scan-summary"]["if"], "always()")

    def test_always_jobs_do_not_depend_on_the_decision(self):
        for workflow, job, body in self.jobs():
            if (workflow, job) in cs.ALWAYS and job not in ("scope", "scan-summary"):
                with self.subTest(job=f"{workflow}/{job}"):
                    self.assertNotIn("needs.scope", json.dumps(body))

    def test_scope_jobs(self):
        for workflow, data in self.workflows.items():
            if not any(w == workflow for w, _ in cs.SCOPED):
                continue
            with self.subTest(workflow=workflow):
                scope = data["jobs"]["scope"]
                # security-gates also reads the runs and the pull requests.
                extra = {"actions": "read", "pull-requests": "read"} if workflow == "security-gates" else {}
                self.assertEqual(scope["permissions"], {"contents": "read", **extra})
                self.assertNotIn("if", scope)
                outputs = set()
                for key, value in cs.SCOPED.items():
                    if key[0] == workflow:
                        outputs.update(value if isinstance(value, tuple) else (value,))
                self.assertLessEqual(outputs, set(scope["outputs"]))
                run = " ".join(step.get("run", "") for step in scope["steps"])
                self.assertIn(f"ci_scope.py decide {workflow}", run)
                self.assertNotIn("${{", run)
                triggers = data.get("on", data.get(True))
                self.assertIn("ready_for_review", triggers["pull_request"]["types"])

    def test_concurrency_never_cancels_a_run_that_is_not_a_pull_request_or_push(self):
        for workflow, data in self.workflows.items():
            with self.subTest(workflow=workflow):
                group = data["concurrency"]["group"]
                cancel = str(data["concurrency"]["cancel-in-progress"])
                self.assertIn("github.event.pull_request.number", group)
                # docs queues by ref, so that main deploys stay in order.
                self.assertIn("github.ref" if workflow == "docs" else "github.run_id", group)
                self.assertTrue(re.search(r"github\.event_name == 'pull_request'", cancel), cancel)

    def test_a_draft_run_cannot_cancel_a_full_run(self):
        suffix = "${{ github.event.pull_request.draft && '-draft' || '' }}"
        for workflow in sorted({w for w, _ in cs.SCOPED}):
            with self.subTest(workflow=workflow):
                self.assertTrue(self.workflows[workflow]["concurrency"]["group"].endswith(suffix))


if __name__ == "__main__":
    unittest.main()
