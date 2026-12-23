"""Tests for .github/scripts/ci_same_tree.py: may a push to main skip the gates?

Only when a full run already passed on the identical tree. Everything unknown
means no.
"""

from __future__ import annotations

import copy
import sys
import unittest
from pathlib import Path

import yaml

HERE = Path(__file__).resolve()
REPO = HERE.parents[3]
sys.path.insert(0, str(HERE.parents[1]))

import ci_same_tree as st  # noqa: E402

ENV = {"EVENT_NAME": "push", "REF": "refs/heads/main", "REPOSITORY": "o/r", "SHA": "m1", "BEFORE": "b0"}
URL = "https://github.com/o/r/actions/runs/7"


def answers():
    run = {"id": 7, "run_number": 3, "status": "completed", "conclusion": "success", "html_url": URL,
           "head_repository": {"full_name": "o/r"}}
    jobs = [{"name": name, "conclusion": "success"} for name in sorted(st.FULL_RUN)]
    jobs.append({"name": "rolling-failure-issue", "conclusion": "skipped"})
    return {
        "repos/o/r/commits/m1/pulls": [{"number": 9, "merge_commit_sha": "m1", "merged_at": "x",
                                        "base": {"ref": "main"}, "head": {"sha": "h1"}}],
        "repos/o/r/git/commits/m1": {"tree": {"sha": "T"}},
        "repos/o/r/git/commits/h1": {"tree": {"sha": "T"}},
        "repos/o/r/compare/b0...h1": {"behind_by": 0},
        "repos/o/r/actions/workflows/security-gates.yml/runs?head_sha=h1&event=pull_request&per_page=100":
            {"workflow_runs": [run]},
        "repos/o/r/actions/runs/7/jobs?filter=latest&per_page=100": {"total_count": len(jobs), "jobs": jobs},
        "repos/o/r/actions/runs/7/artifacts?name=tested-tree-T":
            {"total_count": 1, "artifacts": [{"name": "tested-tree-T"}]},
    }


RUNS = "repos/o/r/actions/workflows/security-gates.yml/runs?head_sha=h1&event=pull_request&per_page=100"
JOBS = "repos/o/r/actions/runs/7/jobs?filter=latest&per_page=100"
TESTED = "repos/o/r/actions/runs/7/artifacts?name=tested-tree-T"


class Lookup(unittest.TestCase):
    def find(self, change=lambda a: None, **env):
        data = copy.deepcopy(answers())
        change(data)
        return st.find({**ENV, **env}, data.__getitem__)

    def assertRunsEverything(self, change=lambda a: None, **env):
        url, why = self.find(change, **env)
        self.assertIsNone(url, why)
        self.assertTrue(why)

    def test_the_same_tree_with_a_full_green_run(self):
        self.assertEqual(self.find()[0], URL)

    def test_only_a_push_to_main(self):
        for env in ({"EVENT_NAME": "schedule"}, {"EVENT_NAME": "workflow_dispatch"}, {"EVENT_NAME": "pull_request"},
                    {"REF": "refs/heads/other"}, {"BEFORE": "0" * 40}, {"BEFORE": ""}):
            with self.subTest(**env):
                self.assertRunsEverything(**env)

    def test_no_pull_request_or_not_merged_as_this_commit(self):
        for change in (lambda a: a.update({"repos/o/r/commits/m1/pulls": []}),
                       lambda a: a["repos/o/r/commits/m1/pulls"][0].update(merge_commit_sha="zz"),
                       lambda a: a["repos/o/r/commits/m1/pulls"][0].update(merged_at=None),
                       lambda a: a["repos/o/r/commits/m1/pulls"][0]["base"].update(ref="x")):
            self.assertRunsEverything(change)

    def test_a_different_tree(self):
        self.assertRunsEverything(lambda a: a["repos/o/r/git/commits/h1"]["tree"].update(sha="U"))

    def test_a_head_that_did_not_contain_main(self):
        # The pull request's run then tested a merge, not this tree.
        self.assertRunsEverything(lambda a: a["repos/o/r/compare/b0...h1"].update(behind_by=1))

    def test_a_run_that_tested_another_tree(self):
        # The pull request had another base then, and was retargeted to main.
        self.assertRunsEverything(lambda a: a.update({TESTED: {"total_count": 0, "artifacts": []}}))
        self.assertRunsEverything(lambda a: a[TESTED]["artifacts"][0].update(name="tested-tree-U"))

    def test_a_run_whose_artifacts_cannot_be_read(self):
        self.assertRunsEverything(lambda a: a.pop(TESTED))

    def test_the_issue_job_may_only_be_skipped(self):
        self.assertRunsEverything(lambda a: a[JOBS]["jobs"][-1].update(conclusion="failure"))

    def test_the_newest_run_must_have_passed(self):
        for field, value in (("conclusion", "failure"), ("status", "in_progress")):
            self.assertRunsEverything(lambda a: a[RUNS]["workflow_runs"][0].update({field: value}))
        self.assertRunsEverything(lambda a: a[RUNS].update(workflow_runs=[]))
        self.assertRunsEverything(lambda a: a[RUNS]["workflow_runs"].append(
            {**a[RUNS]["workflow_runs"][0], "id": 8, "run_number": 4, "conclusion": "failure"}))
        self.assertRunsEverything(lambda a: a[RUNS]["workflow_runs"][0].update(head_repository={"full_name": "f/r"}))

    def test_a_cancelled_run_is_passed_over(self):
        url, _ = self.find(lambda a: a[RUNS]["workflow_runs"].append(
            {**a[RUNS]["workflow_runs"][0], "id": 8, "run_number": 4, "conclusion": "cancelled"}))
        self.assertEqual(url, URL)

    def test_a_skipped_or_missing_job_means_it_was_not_a_full_run(self):
        self.assertRunsEverything(lambda a: a[JOBS]["jobs"][0].update(conclusion="skipped"))

        def drop(a):
            # A draft that ran one runtime variant skips no job by name.
            a[JOBS]["jobs"] = [j for j in a[JOBS]["jobs"] if j["name"] != "G4 runtime (raw)"]
            a[JOBS]["total_count"] -= 1
        self.assertRunsEverything(drop)
        self.assertRunsEverything(lambda a: a[JOBS].update(total_count=200))

    def test_any_error_runs_everything(self):
        self.assertRunsEverything(lambda a: a.pop("repos/o/r/compare/b0...h1"))
        self.assertRunsEverything(lambda a: a.update({JOBS: "nonsense"}))


class Workflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = yaml.safe_load((REPO / ".github/workflows/security-gates.yml").read_text(encoding="utf-8"))

    def test_the_expected_jobs_are_the_jobs_of_the_workflow(self):
        names = set()
        for job, body in self.data["jobs"].items():
            if job == st.NOTIFY:
                continue
            name = body.get("name", job)
            if "matrix" in name:
                names.update(name.replace("${{ matrix.variant }}", v) for v in st.ci_scope.VARIANTS)
            else:
                names.add(name)
        self.assertEqual(names, set(st.FULL_RUN))

    def test_only_the_gate_jobs_can_be_skipped(self):
        outputs = self.data["jobs"]["scope"]["outputs"]
        for name, off in (("gates", "'false'"), ("images", "'[]'"), ("runtime", "'[]'")):
            self.assertEqual(outputs[name],
                             f"${{{{ steps.reuse.outputs.run && {off} || steps.decide.outputs.{name} }}}}")

    def test_a_pull_request_run_records_the_tree_it_tested(self):
        steps = self.data["jobs"]["scope"]["steps"]
        tree = next(s for s in steps if s.get("id") == "tree")
        self.assertEqual(tree["if"], "github.event_name == 'pull_request'")
        self.assertIn("git rev-parse 'HEAD^{tree}'", tree["run"])
        upload = next(s for s in steps if "upload-artifact" in s.get("uses", ""))
        self.assertEqual(upload["with"]["name"], "tested-tree-${{ steps.tree.outputs.tree }}")
        self.assertIs(upload["with"]["overwrite"], True)
        # The checkout is the merge ref: no other ref may be asked for.
        checkout = next(s for s in steps if "actions/checkout" in s.get("uses", ""))
        self.assertNotIn("ref", checkout["with"])

    def test_a_failed_weekly_run_opens_an_issue(self):
        job = self.data["jobs"][st.NOTIFY]
        self.assertEqual(set(job["needs"]), set(self.data["jobs"]) - {st.NOTIFY})
        self.assertEqual(job["if"], "failure() && github.event_name == 'schedule'")
        self.assertEqual(job["permissions"], {"issues": "write"})

    def test_it_still_runs_every_week(self):
        triggers = self.data.get("on", self.data.get(True))
        self.assertTrue(triggers["schedule"][0]["cron"].endswith(" * * 1"))


if __name__ == "__main__":
    unittest.main()
