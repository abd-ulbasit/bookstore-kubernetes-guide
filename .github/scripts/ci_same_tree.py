#!/usr/bin/env python3
"""On a push to main, find the full security-gates run of the identical tree.

A squash merge of a branch that was up to date makes a commit on main with the
tree of the pull request's head, which its full run has just passed. Then the
gate jobs need not run again. Writes `run=<url>` to GITHUB_OUTPUT when that is
proven, and nothing otherwise: any doubt, and any error, runs everything.

Reads EVENT_NAME, REF, REPOSITORY, SHA, BEFORE and GH_TOKEN from the
environment. It needs only read access.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.request

import ci_scope

WORKFLOW = "security-gates.yml"
# Every job of a full run, by name. A draft run that skipped something lacks
# one, or has it as skipped. A test compares this with the workflow.
FULL_RUN = frozenset([
    "scope", "gates-test + G7 lab evidence", "G1+G2 static, whole guide", "G1+G3 admission, whole guide (kind)",
    "chapters (whole guide, outlines report only)", "G5 exceptions registry", "images (bookstore)",
    *[f"G4 runtime ({variant})" for variant in ci_scope.VARIANTS],
])

# Runs only when the weekly run fails, so a pull request run has it as skipped.
NOTIFY = "rolling-failure-issue"


def find(env, get):
    """(run URL, or None; why)."""
    try:
        return _find(env, get)
    except Exception as exc:  # fail open, whatever went wrong
        return None, f"the lookup failed ({type(exc).__name__})"


def _find(env, get):
    if env.get("EVENT_NAME") != "push" or env.get("REF") != "refs/heads/main":
        return None, "this is not a push to main"
    repo, sha, before = env["REPOSITORY"], env["SHA"], env.get("BEFORE", "")
    if not before.strip("0"):
        return None, "the previous commit of main is unknown"
    pulls = [p for p in get(f"repos/{repo}/commits/{sha}/pulls")
             if p["merge_commit_sha"] == sha and p["merged_at"] and p["base"]["ref"] == "main"]
    if len(pulls) != 1:
        return None, "no single pull request was merged as this commit"
    head = pulls[0]["head"]["sha"]
    tree = get(f"repos/{repo}/git/commits/{sha}")["tree"]["sha"]
    if tree != get(f"repos/{repo}/git/commits/{head}")["tree"]["sha"]:
        return None, "the tree differs from the pull request's head"
    # A run against main tests the head merged into main. That is the head's own
    # tree only if the head already contained main. Which base the run really
    # used is checked below, by the tree it recorded.
    if get(f"repos/{repo}/compare/{before}...{head}")["behind_by"] != 0:
        return None, "the pull request's head did not contain the previous commit of main"
    runs = get(f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?head_sha={head}&event=pull_request&per_page=100")
    runs = [r for r in runs["workflow_runs"] if r["conclusion"] != "cancelled"]
    if not runs:
        return None, "the head has no run of this workflow"
    run = max(runs, key=lambda r: r["run_number"])
    if run["status"] != "completed" or run["conclusion"] != "success":
        return None, "the newest run of the head did not succeed"
    if run["head_repository"]["full_name"] != repo:
        return None, "the run was for a fork"
    jobs = get(f"repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")
    if jobs["total_count"] != len(jobs["jobs"]):
        return None, "the run's jobs could not all be read"
    if any(job["conclusion"] != "success" and (job["name"], job["conclusion"]) != (NOTIFY, "skipped")
           for job in jobs["jobs"]):
        return None, "the run skipped or failed a job"
    if not FULL_RUN <= {job["name"] for job in jobs["jobs"]}:
        return None, "the run was not a full run"
    # The pull request may have had another base when the run was made.
    name = f"tested-tree-{tree}"
    recorded = get(f"repos/{repo}/actions/runs/{run['id']}/artifacts?name={name}")
    if recorded["total_count"] < 1 or all(a["name"] != name for a in recorded["artifacts"]):
        return None, "the run did not record that it tested this tree"
    return run["html_url"], "a full run passed on the identical tree"


def github(env):
    def get(path):
        request = urllib.request.Request(f"https://api.github.com/{path}", headers={
            "Accept": "application/vnd.github+json", "Authorization": f"Bearer {env['GH_TOKEN']}"})
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    return get


def main() -> int:
    url, why = find(os.environ, github(os.environ))
    if url:
        text = f"The gate jobs are skipped: {why}. The run that did the work: {url}"
        lines = {"GITHUB_OUTPUT": f"run={url}", "GITHUB_STEP_SUMMARY": text}
    else:
        text = f"Every gate runs: {why}."
        lines = {"GITHUB_STEP_SUMMARY": text}
    print(text)
    for variable, line in lines.items():
        path = os.environ.get(variable)
        if path:
            with open(path, "a", encoding="utf-8") as handle:
                handle.write(line + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
