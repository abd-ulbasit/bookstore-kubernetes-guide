#!/usr/bin/env python3
"""Prove `make lab-start` and `make lab-check` for one chapter, on a cluster.

    python3 .github/scripts/lab_proof.py 02.03

It needs a machine without the chapter's kind cluster, such as a runner, and
works through the chapter as a reader does:

    1. lab-start on no cluster, timed
    2. lab-check fails, because nothing of the lab is done
    3. lab-start again
    4. the chapter's own commands, read from the chapter ([proof] walk)
    5. lab-check passes
    6. one thing is broken ([proof] break): exactly the checks named in
       [proof] fails do not pass
    7. lab-start once more: the same points are open as in 2
    8. when the lab starts from another one: lab-start and the commands of that
       one, then lab-start of this one: the same points are open again

After every lab-start of the lab, the cluster must hold the same objects as
after the first one.

Exit code 0 only when every one of them held. A command of the chapter that
fails shows in the log. It fails the proof only when lab-check reads what the
command should have made: some commands fail on purpose, and nothing here tells
those apart. The workflow is lab-commands.yml.
"""

from __future__ import annotations

import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "full-guide/examples/labs"))
import lab as labs  # noqa: E402

BETWEEN = "\nsleep 2; jobs >/dev/null 2>&1\n"  # a port-forward gets ready; `kill %1` counts from 1 again


def walk_script(lab: labs.Lab) -> str:
    """The chapter's blocks as one bash script, each printed before it runs."""
    parts = []
    for step in labs.compile_steps(lab, lab.proof["walk"]):
        if step.file:
            continue
        shown = "\n".join("  $ " + line for line in step.script.splitlines())
        parts.append(f"cat <<'LAB_PROOF_SHOWN'\n\n== {step.label}\n{shown}\nLAB_PROOF_SHOWN\n{step.script}")
    return BETWEEN.join(parts) + "\nfor job in $(jobs -p); do kill \"$job\" 2>/dev/null; done\nexit 0\n"


def not_yet(output: str) -> list[str]:
    return re.findall(r"^not yet  \d+\. (.*)$", output, re.M)


# Kinds that say nothing about a lab: the cluster makes, names and removes these
# objects by itself. The last two are different: lab-start leaves definitions
# alone, because other work may depend on them. An APIService comes with each
# group of them, and a policy with those of the Gateway API.
NOT_COMPARED = {"certificatesigningrequests.certificates.k8s.io", "clustertrustbundles.certificates.k8s.io",
                "componentstatuses", "endpoints", "events", "events.events.k8s.io", "ipaddresses.networking.k8s.io",
                "leases.coordination.k8s.io", "persistentvolumes",
                "nodes.metrics.k8s.io", "pods.metrics.k8s.io",  # readings, where metrics-server runs
                "customresourcedefinitions.apiextensions.k8s.io", "apiservices.apiregistration.k8s.io"}
LEFT_ALONE = "safe-upgrades.gateway.networking.k8s.io"
COLUMNS = "KIND:.kind,NAMESPACE:.metadata.namespace,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].kind"


def rows(text: str) -> set[str]:
    """The objects that someone applied, from COLUMNS: one with an owner, such as a Pod of a Deployment, is not one."""
    found = set()
    for kind, namespace, name, owner in (line.split() for line in text.splitlines() if line.strip()):
        if owner == "<none>" and name != LEFT_ALONE and not name.startswith("helper-pod-"):  # of the volume provisioner
            name = re.sub(r"^(sh\.helm\.release\.v1\..*)\.v\d+$", r"\1", name)  # one Secret for each upgrade
            found.add(f"{kind} {name}" + (f" in {namespace}" if namespace != "<none>" else ""))
    return found


def difference(before: set[str], now: set[str]) -> list[str]:
    """What the cluster has too much or too little. A Job may be gone: the migrate Job removes itself after 10 minutes."""
    return ([f"too much: {item}" for item in sorted(now - before)]
            + [f"missing: {item}" for item in sorted(before - now) if not item.startswith("Job ")])


class Proof:
    def __init__(self, chapter: str):
        self.lab, self.failures, self.rows = labs.load(chapter), [], []
        self.first, self.missing = None, []  # the objects and the open points after the first lab-start

    def title(self, text: str) -> None:
        print(f"\n########## {self.lab.id}: {text}", flush=True)

    def held(self, what: str, true: bool, detail: str = "") -> None:
        print(f"---------- {'held' if true else 'DID NOT HOLD'}: {what}{' (' + detail + ')' if detail else ''}", flush=True)
        self.rows.append((what, true, detail))
        if not true:
            self.failures.append(what)

    def start(self, what: str, lab: labs.Lab | None = None) -> None:
        lab = lab or self.lab
        self.title(what)
        began = time.monotonic()
        code = subprocess.run(["make", "-C", str(ROOT), "--no-print-directory", "lab-start", f"CH={lab.id}"]).returncode
        self.held(what, code == 0, labs.took(time.monotonic() - began))
        if code:
            raise SystemExit(self.report())
        if lab is not self.lab:
            return
        if self.first is None:
            self.first = self.objects()
            return
        wrong = difference(self.first, self.objects())
        for _ in range(3):
            if not wrong:
                break
            time.sleep(5)  # the namespace controller, say, needs a moment
            wrong = difference(self.first, self.objects())
        self.held(f"the cluster holds the {len(self.first)} objects of the first lab-start and no other", not wrong, ", ".join(wrong))

    def objects(self) -> set[str]:
        """Every object in the cluster by name, and the labels of the namespaces."""
        def kubectl(*args: str) -> str:
            return subprocess.run(["kubectl", *args], env=env, stdout=subprocess.PIPE, encoding="utf-8", check=True).stdout

        with labs.only(self.lab.cluster) as env:
            kinds = set(kubectl("api-resources", "--verbs=list", "-o", "name").split()) - NOT_COMPARED
            found = rows(kubectl("get", ",".join(sorted(kinds)), "-A", "--no-headers", "-o", f"custom-columns={COLUMNS}"))
            labels = kubectl("get", "namespaces", "--no-headers", "-o", "custom-columns=NAME:.metadata.name,LABELS:.metadata.labels")
            return found | {f"Labels of {' '.join(line.split())}" for line in labels.splitlines()}

    def back_at_the_start(self, what: str) -> None:
        code, missing = self.check()
        other = ", ".join(sorted(set(self.missing) ^ set(missing)))
        self.held(what, code == 1 and missing == self.missing,
                  f"{len(missing)} of {len(self.lab.checks)} not yet" + (f"; different: {other}" if other else ""))

    def check(self) -> tuple[int, list[str]]:
        result = subprocess.run([sys.executable, str(ROOT / "full-guide/examples/labs/lab.py"), "check", self.lab.id],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace")
        print(result.stdout, flush=True)
        return result.returncode, not_yet(result.stdout)

    def bash(self, script: str, directory: str = ".") -> int:
        with labs.only(self.lab.cluster) as env:
            return subprocess.run(["bash", "-c", script], env=env, cwd=labs.GUIDE / directory,
                                  stdin=subprocess.DEVNULL, stderr=subprocess.STDOUT).returncode

    def walk(self, lab: labs.Lab) -> None:
        """Save the chapter's files and run its commands."""
        for step in labs.compile_steps(lab, lab.proof["walk"]):
            if step.file:
                (labs.GUIDE / step.file[0]).write_text(step.file[1], encoding="utf-8")
        began = time.monotonic()
        self.bash(walk_script(lab), lab.proof.get("directory", "."))
        print(f"\nThe commands took {labs.took(time.monotonic() - began)}.")
        print("The memory of the cluster's nodes after them:", flush=True)
        nodes = subprocess.run(["kind", "get", "nodes", "--name", lab.cluster], stdout=subprocess.PIPE, encoding="utf-8").stdout.split()
        subprocess.run(["docker", "stats", "--no-stream", "--format", "  {{.Name}} {{.MemUsage}}", *nodes])

    def report(self) -> int:
        print(f"\n### {self.lab.id}: {'DID NOT HOLD' if self.failures else 'all held'}\n")
        for what, true, detail in self.rows:
            print(f"- {'held' if true else 'DID NOT HOLD'}: {what}{' (' + detail + ')' if detail else ''}")
        return 1 if self.failures else 0

    def run(self) -> int:
        lab = self.lab
        if lab.cluster in labs.kind_clusters():
            raise SystemExit(f"The kind cluster {lab.cluster} exists. The proof starts without it: "
                             f"kind delete cluster --name {lab.cluster}")
        self.start("lab-start on a machine without the cluster")

        self.title("lab-check before the lab")
        code, self.missing = self.check()
        self.held("lab-check fails before the lab", code == 1 and bool(self.missing),
                  f"{len(self.missing)} of {len(lab.checks)} not yet")

        self.start("lab-start a second time")

        self.title("the chapter's own commands")
        self.walk(lab)

        self.title("lab-check after the lab")
        code, missing = self.check()
        self.held("lab-check passes after the chapter's own commands", code == 0, ", ".join(missing))

        self.title(f"break one thing: {lab.proof['break']}")
        self.bash(lab.proof["break"])
        code, missing = self.check()
        for _ in range(3):
            if missing:
                break
            print("Nothing fails yet. A gateway needs a moment to learn of a change, so check once more.", flush=True)
            time.sleep(10)
            code, missing = self.check()
        wanted = labs.lines(lab.proof["fails"])
        self.held("exactly the matching line fails when one thing is broken", code == 1 and missing == wanted,
                  ", ".join(missing) or "nothing failed")

        self.start("lab-start after the lab")
        self.back_at_the_start("lab-check has the same points open as before the lab")

        if lab.options.get("after"):
            base = labs.load(lab.options["after"])
            self.start(f"lab-start {base.id}, the lab before this one", base)
            self.title(f"the commands of {base.id}")
            self.walk(base)
            self.start(f"lab-start after the lab of {base.id}")
            self.back_at_the_start(f"lab-check has the same points open after the lab of {base.id}")
        return self.report()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    try:
        sys.exit(Proof(sys.argv[1]).run())
    except labs.Stop as exc:
        raise SystemExit(str(exc)) from exc
