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
    7. lab-start once more: the lab is back at its first step, so lab-check
       fails again

Exit code 0 only when every one of them held. The workflow is lab-commands.yml.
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


class Proof:
    def __init__(self, chapter: str):
        self.lab, self.failures, self.rows = labs.load(chapter), [], []

    def title(self, text: str) -> None:
        print(f"\n########## {self.lab.id}: {text}", flush=True)

    def held(self, what: str, true: bool, detail: str = "") -> None:
        print(f"---------- {'held' if true else 'DID NOT HOLD'}: {what}{' (' + detail + ')' if detail else ''}", flush=True)
        self.rows.append((what, true, detail))
        if not true:
            self.failures.append(what)

    def start(self, what: str) -> None:
        self.title(what)
        began = time.monotonic()
        code = subprocess.run(["make", "-C", str(ROOT), "--no-print-directory", "lab-start", f"CH={self.lab.id}"]).returncode
        self.held(what, code == 0, labs.took(time.monotonic() - began))
        if code:
            raise SystemExit(self.report())

    def check(self) -> tuple[int, list[str]]:
        result = subprocess.run([sys.executable, str(ROOT / "full-guide/examples/labs/lab.py"), "check", self.lab.id],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace")
        print(result.stdout, flush=True)
        return result.returncode, not_yet(result.stdout)

    def bash(self, script: str, directory: str = ".") -> int:
        with labs.only(self.lab.cluster) as env:
            return subprocess.run(["bash", "-c", script], env=env, cwd=labs.GUIDE / directory,
                                  stdin=subprocess.DEVNULL, stderr=subprocess.STDOUT).returncode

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
        code, missing = self.check()
        self.held("lab-check fails before the lab", code == 1 and bool(missing), f"{len(missing)} of {len(lab.checks)} not yet")

        self.start("lab-start a second time")

        self.title("the chapter's own commands")
        for step in labs.compile_steps(lab, lab.proof["walk"]):
            if step.file:
                (labs.GUIDE / step.file[0]).write_text(step.file[1], encoding="utf-8")
        began = time.monotonic()
        self.bash(walk_script(lab), lab.proof.get("directory", "."))
        print(f"\nThe commands took {labs.took(time.monotonic() - began)}.")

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
        code, missing = self.check()
        self.held("lab-check fails again, so the lab is back at its start", code == 1, f"{len(missing)} of {len(lab.checks)} not yet")
        return self.report()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    try:
        sys.exit(Proof(sys.argv[1]).run())
    except labs.Stop as exc:
        raise SystemExit(str(exc)) from exc
