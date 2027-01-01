#!/usr/bin/env python3
"""Decide which checks a pull request run needs.

A ready pull request, a push, a schedule or a manual run: everything, except
that a manual run of lab-commands can name its chapters. A draft:
only what the changed files affect. GitHub refuses to merge a draft, so the
head that is merged has had the full set.

The rule that must never break: when in doubt, run everything. An unknown path,
a changed workflow, script or Makefile, an empty diff or a diff that cannot be
computed all do. A wrong rule should cost minutes, never a check.

    ci_scope.py decide WORKFLOW   read the event from the environment, write
                                  GITHUB_OUTPUT and the step summary
    ci_scope.py keep              directories on stdin; print those holding a
                                  changed file (CHANGED_DIRS from `decide`)
"""

from __future__ import annotations

import configparser
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

# --- What exists. The tests compare these with the tree and the workflows. ----

SERVICES = ("catalog", "orders", "payments-worker", "storefront")
GO_SERVICES = ("auth", "catalog", "events", "orders", "payments-gateway", "payments-worker",
               "recommendations", "search")
VARIANTS = ("raw", "helm", "kustomize-dev", "kustomize-staging", "kustomize-prod")
KUSTOMIZE_VARIANTS = VARIANTS[2:]
TERRAFORM = tuple(f"full-guide/examples/{t}" for t in (
    "bookstore-platform/terraform", "bookstore-platform/terraform-account-baseline",
    "bookstore-platform/terraform/multi-region", "gke/terraform", "aks/terraform",
    "infra-repo/envs/dev", "infra-repo/envs/prod"))
# A root with a lock file that the terraform job has never covered.
TERRAFORM_NOT_IN_CI = ("full-guide/examples/bookstore/policy/terraform",)
EXAMPLE_DIRS = ("aks", "ask-books", "bookstore", "bookstore-platform", "checkpoint-calc", "controller-engineering",
                "etcd-operator", "external-controller", "gke", "inference-fleet", "infra-repo", "labs",
                "llm-gateway", "ml-submit", "model-release", "node-repair", "ops-scripts", "partition-lab",
                "scheduler-plugin", "security-lab", "services", "serving-calc", "ship-to-customer")


def read_labs() -> dict[str, dict]:
    """The [lab] section of each file for `make lab-start` and `make lab-check`."""
    found = {}
    for path in sorted((Path(__file__).resolve().parents[2] / "full-guide/examples/labs").glob("*.ini")):
        ini = configparser.ConfigParser(interpolation=None, delimiters=("=",), empty_lines_in_values=False)
        ini.read(path, encoding="utf-8")
        # `block 06.01 "..."` and `save 06.06 FILE` read another lab's chapter.
        borrowed = re.findall(r"^\s*(?:block|save) (\d\d\.\d\d) ", path.read_text(encoding="utf-8"), re.M)
        found[path.stem] = {**ini["lab"], "borrows": " ".join(sorted(set(borrowed)))}
    return found


LABS = read_labs()


def lab_and_before(lab: str) -> list[str]:
    """The lab and every lab whose result it starts from."""
    chain = [lab]
    while LABS[chain[-1]].get("after") in LABS and LABS[chain[-1]]["after"] not in chain:
        chain.append(LABS[chain[-1]]["after"])
    return chain


# Outputs that are JSON lists, with their full value.
MATRICES = {"pipeline": SERVICES, "images": SERVICES, "runtime": VARIANTS,
            "go_services": GO_SERVICES, "terraform": TERRAFORM, "labs": tuple(LABS)}
FLAGS = ("gates", "helm", "kustomize", "controls", "gauntlet")

# --- Rules: what a changed path needs in a draft. -----------------------------
#
# Every rule that matches adds its needs. A path that no rule matches, or that
# matches an EVERYTHING rule, runs everything. A need is a flag, or
# "output:entry" for one entry of a list ("output:*" for all of them).
#
# The image scan and govulncheck are not listed: their matrices are discovered,
# and `keep` drops the directories with no changed file. Each builds from its
# own directory only. govulncheck's verdict also reads .trivyignore.yaml, so a
# draft that changes only that file scans no module; a ready pull request does.

EVERYTHING = "everything"
_E = r"full-guide/examples/"
_B = r"full-guide/examples/bookstore/"
_P = r"full-guide/examples/bookstore-platform/"
_SVC = "|".join(SERVICES)
# The labs that start from the Bookstore's own images and manifests.
_BOOKSTORE_LABS = tuple(f"labs:{lab}" for lab in LABS if any(LABS[i].get("images") for i in lab_and_before(lab)))
_GOSVC = "|".join(GO_SERVICES)

RULES: list[tuple[str, tuple[str, ...]]] = [
    (r"\.github/(workflows|scripts)/|Makefile$", (EVERYTHING,)),
    # Read by no scoped job (the docs build, links and host paths always run).
    (r"(README|CHANGELOG|CONTRIBUTING|SECURITY|SECURITY-SCAN)\.md$|LICENSE$|CODEOWNERS$", ()),
    (r"docs/|mkdocs\.yml$|requirements\.txt$|tools/diagrams/|full-guide/(stylesheets|javascripts)/", ()),
    # Search, menu, meanings and the chapters' short view: only the docs build
    # and its tests use them.
    (r"tools/(reader|essentials)/", ()),
    (r"\.github/(ISSUE_TEMPLATE/|PULL_REQUEST_TEMPLATE\.md$)", ()),
    # G1 to G3 and G5: chapters, example trees and the two registries.
    (r"full-guide/(?!examples/|stylesheets/|javascripts/)", ("gates",)),
    # The gauntlet's app pack builds a program from the orders service and its
    # own files (app/, and app-base.sh, which builds the image).
    (_E + r"(services/orders/|security-lab/labs/g-gauntlet/app)", ("gauntlet",)),
    (r"full-guide/examples/(%s)/" % "|".join(EXAMPLE_DIRS), ("gates",)),
    (r"\.trivyignore\.yaml$|security/|\.github/security-gates-(enforced|report-only)\.txt$", ("gates",)),
    # G4 deploys every service in each form, so a service change runs all forms.
    (_B + r"app/(README\.md$|(%s)/)" % _SVC, ("runtime:*", "pipeline:catalog")),
    *[(_B + f"app/{s}/", (f"pipeline:{s}",)) for s in SERVICES],
    (_B + r"raw-manifests/", ("runtime:raw", *_BOOKSTORE_LABS)),
    (_B + r"app/(%s)/" % _SVC, _BOOKSTORE_LABS),
    # 04.03 builds no image, and its lab-start applies this one file.
    (_B + r"raw-manifests/35-priorityclasses\.yaml$", ("labs:04.03",)),
    # 05.02 builds no image, and its walk applies the data tier's manifests.
    (_B + r"raw-manifests/", ("labs:05.02",)),
    (_B + r"helm/", ("runtime:helm", "helm", "labs:07.01")),
    # catalog is the pipeline leg that also reads the overlays, the policy and,
    # for secrets, every commit.
    (_B + r"kustomize/", ("kustomize", "pipeline:catalog", "labs:07.02", *[f"runtime:{v}" for v in KUSTOMIZE_VARIANTS])),
    (r"full-guide/examples/security-lab/kind/", ("runtime:*", "labs:*")),
    # lab-start and lab-check: a chapter's text is part of its own lab and of
    # every lab that starts from its result. The labs of 02.08 and 03.06 are scripts.
    (_E + r"labs/(?!README\.md$)", ("labs:*",)),
    *[(re.escape(f"full-guide/{LABS[lab]['chapter']}"),
       tuple(f"labs:{later}" for later in LABS
             if lab in lab_and_before(later)
             or any(lab in LABS[i]["borrows"].split() for i in lab_and_before(later)))) for lab in LABS],
    (_E + r"security-lab/labs/02-08\.sh$", ("labs:02.08",)),
    (_E + r"security-lab/labs/03-06\.sh$", ("labs:03.06",)),
    # 05.10 applies the capstone overlays, which build on the kustomize base,
    # and 05.05 copies the seccomp profiles into its node.
    (_B + r"(kustomize|security-lab)/", ("labs:05.10",)),
    (_E + r"security-lab/profiles/", ("labs:05.05",)),
    # The AppProjects that 07.04 applies, and the Rollout that 07.05 applies.
    (_B + r"argocd/", ("labs:07.04",)),
    (_B + r"argocd/rollouts/", ("labs:07.05",)),
    # 08.04 applies the second tenant, and 08.05 the database cluster.
    (_B + r"operators/second-tenant\.yaml$", ("labs:08.04",)),
    (_B + r"operators/cnpg-", ("labs:08.05",)),
    # 09.01 applies the prod overlay.
    (_B + r"kustomize/", ("labs:09.01",)),
    (_B + r"ci/", ("controls", "pipeline:*")),
    (_B + r"policy/", ("controls", "pipeline:catalog")),
    *[(_P + f"app/{s}/", (f"go_services:{s}",)) for s in GO_SERVICES],
    *[(re.escape(t) + "/", (f"terraform:{t}",)) for t in TERRAFORM],
    # Both infra-repo roots use this module.
    (_E + r"infra-repo/modules/", tuple(f"terraform:{t}" for t in TERRAFORM if "/infra-repo/" in t)),
]

# A new service directory is unknown until it is listed above.
UNLISTED = re.compile(_B + r"app/(?!(%s)/)[^/]+/|" % _SVC + _P + r"app/(?!(%s)/)[^/]+/" % _GOSVC)

# --- Every pull request job: scoped by an output, or always run. --------------

# What the step summary calls a group of steps inside a job.
STEPS = {"helm": "helm-lint, helm-template-count", "kustomize": "kustomize-counts",
         "gauntlet": "the gauntlet app pack's program"}

SCOPED = {
    ("security-gates", "static"): "gates",
    ("security-gates", "admission"): "gates",
    ("security-gates", "chapters"): "gates",
    ("security-gates", "registry"): "gates",
    ("security-gates", "images"): "images",
    ("security-gates", "runtime"): "runtime",
    ("bookstore-pipeline-check", "pipeline"): "pipeline",
    ("bookstore-pipeline-check", "controls"): "controls",
    ("bookstore-pipeline-check", "controls-history"): "controls",
    ("bookstore-pipeline-check", "fixture-image"): "controls",
    ("bookstore-pipeline-check", "controls-image"): "controls",
    ("bookstore-pipeline-check", "control-zap"): "controls",
    # One job, two groups of steps: each group has its own flag.
    ("example-trees-check", "rendered-manifests"): ("helm", "kustomize"),
    ("example-trees-check", "terraform-fmt-validate"): "terraform",
    ("example-trees-check", "go-services"): "go_services",
    ("lab-commands", "prove"): "labs",
    ("security-scan", "image-scan"): "changed_dirs",
    ("security-scan", "govulncheck"): "changed_dirs",
}

ALWAYS = (
    # gates-test also runs G7, the lab evidence.
    ("security-gates", "scope"), ("security-gates", "gates-test"),
    ("bookstore-pipeline-check", "scope"),
    ("docs", "build"),
    ("example-trees-check", "scope"), ("example-trees-check", "hygiene"),  # link and host-path checks
    ("example-trees-check", "event-compatibility"), ("example-trees-check", "release-checks"),
    ("lab-commands", "scope"),
    ("link-check", "lychee"),
    ("secret-scan", "gitleaks"),
    # trivy reads the whole repository; the acceptance checks take seconds.
    ("security-scan", "scope"), ("security-scan", "trivy"), ("security-scan", "acceptance"),
    ("security-scan", "scan-summary"),
)

NOT_ON_PULL_REQUESTS = (
    ("docs", "deploy"), ("docs", "rolling-failure-issue"), ("example-trees-check", "rolling-failure-issue"),
    ("secret-scan", "rolling-failure-issue"), ("security-scan", "rolling-failure-issue"),
    ("security-gates", "rolling-failure-issue"), ("link-check", "digest-pins"),
)


@dataclass
class Scope:
    full: bool
    reason: str
    values: dict
    changed_dirs: object  # "all", or a sorted list of directories


def everything(reason: str) -> Scope:
    values: dict = {flag: True for flag in FLAGS}
    values.update({name: list(entries) for name, entries in MATRICES.items()})
    return Scope(True, reason, values, "all")


def decide(files: list[str]) -> Scope:
    """What a draft that changed these files must run."""
    if not files:
        return everything("the diff is empty")
    needs: set[str] = set()
    for path in files:
        matched = [found for pattern, found in RULES if re.match(pattern, path)]
        if not matched or UNLISTED.match(path) or any(EVERYTHING in found for found in matched):
            return everything(f"of the changed path {path!r}")
        needs.update(need for found in matched for need in found)

    values: dict = {flag: flag in needs for flag in FLAGS}
    for name, entries in MATRICES.items():
        values[name] = [e for e in entries if f"{name}:*" in needs or f"{name}:{e}" in needs]
    # The runtime gate loads all four images.
    values["images"] = list(SERVICES) if values["runtime"] else []

    dirs = set()
    for path in files:
        parts = path.split("/")[:-1]
        dirs.update("/".join(parts[: i + 1]) for i in range(len(parts)))
    return Scope(False, "draft", values, sorted(dirs))


def keep(dirs: list[str], changed_dirs) -> list[str]:
    return [d for d in dirs if changed_dirs == "all" or d in changed_dirs]


def changed_files(base: str, head: str, cwd=None) -> list[str]:
    # --no-renames lists a rename as a deletion and an addition: both sides.
    out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", f"{base}...{head}", "--"],
                         cwd=cwd, check=True, capture_output=True).stdout
    return [p for p in out.decode("utf-8", "surrogateescape").split("\0") if p]


def only_labs(names: list[str]) -> Scope:
    """A manual run that names chapters: those labs. An unknown name raises, it is never dropped."""
    unknown = sorted(set(names) - set(LABS))
    if unknown:
        raise ValueError(f"no lab file for {', '.join(map(repr, unknown))}; there are: {' '.join(LABS)}")
    scope = everything("the run names its chapters")
    scope.full = False
    scope.values["labs"] = [lab for lab in LABS if lab in names]
    return scope


def is_draft(env) -> bool:
    return env.get("EVENT_NAME") == "pull_request" and env.get("PR_DRAFT") == "true"


def from_event(env, diff=changed_files) -> Scope:
    # Only lab-commands sets CHAPTERS, from the input of a manual run.
    names = env.get("CHAPTERS", "").split()
    if names and env.get("EVENT_NAME") == "workflow_dispatch":
        return only_labs(names)
    if not is_draft(env):
        return everything("this is not a draft pull request")
    base, head = env.get("BASE_SHA", ""), env.get("HEAD_SHA", "")
    if not base or not head:
        return everything("the commits to compare are unknown")
    try:
        return decide(diff(base, head))
    except Exception as exc:  # fail open, whatever went wrong
        return everything(f"the diff could not be computed ({type(exc).__name__})")


def summary(workflow: str, scope: Scope, draft: bool) -> str:
    if not draft and not scope.full:
        return f"Manual run of the named chapters only: {', '.join(scope.values['labs'])}."
    if not draft:
        return "Full run: every check in this workflow runs."
    if scope.full:
        return f"draft, but everything runs because {scope.reason}."
    skipped = []
    for (name, job), output in SCOPED.items():
        if name != workflow:
            continue
        if output == "changed_dirs":
            skipped.append(f"{job}: every directory with no changed file (listed by the scope job)")
        elif isinstance(output, tuple):
            skipped += [f"{job}: {STEPS[flag]}" for flag in output if not scope.values[flag]]
        elif output in FLAGS:
            if not scope.values[output]:
                skipped.append(job)
        else:
            left = [e for e in MATRICES[output] if e not in scope.values[output]]
            if left:
                skipped.append(f"{job}: {', '.join(left)}")
    # A step of the go-services job with a flag of its own.
    if workflow == "example-trees-check" and not scope.values["gauntlet"]:
        skipped.append(f"go-services: {STEPS['gauntlet']}")
    if not skipped:
        return "draft: nothing in this workflow was skipped."
    head = "draft: these checks were skipped, the full set runs when the pull request is marked ready"
    return "\n".join([head, "", *[f"- {line}" for line in skipped]])


def append(variable: str, text: str) -> None:
    path = os.environ.get(variable)
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(text + "\n")


def main(argv: list[str]) -> int:
    if argv[:1] == ["decide"] and len(argv) == 2:
        try:
            scope = from_event(os.environ)
        except ValueError as exc:  # a chapter that was asked for and is not there
            print(f"Cannot run: {exc}", file=sys.stderr)
            return 1
        lines = [f"full={str(scope.full).lower()}"]
        lines += [f"{k}={json.dumps(v)}" for k, v in scope.values.items()]
        lines.append("changed_dirs=" + ("all" if scope.changed_dirs == "all" else json.dumps(scope.changed_dirs)))
        append("GITHUB_OUTPUT", "\n".join(lines))
        text = summary(argv[1], scope, is_draft(os.environ))
        append("GITHUB_STEP_SUMMARY", text)
        # The reason can quote a file name. repr() keeps it on one line, so it
        # cannot start a workflow command in the log.
        print("\n".join(lines))
        print(text)
        return 0
    if argv == ["keep"]:
        raw = os.environ.get("CHANGED_DIRS", "")
        try:
            changed = json.loads(raw)
            assert isinstance(changed, list)
        except (ValueError, AssertionError):
            changed = "all"
        dirs = [line for line in sys.stdin.read().splitlines() if line]
        kept = keep(dirs, changed)
        left = [d for d in dirs if d not in kept]
        if left:
            append("GITHUB_STEP_SUMMARY", "\n".join(
                ["draft: these directories were skipped, the full set runs when the pull request is marked ready", "",
                 *[f"- {d}" for d in left]]))
        print("\n".join(kept))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
