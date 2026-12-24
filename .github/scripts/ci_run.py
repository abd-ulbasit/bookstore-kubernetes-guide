#!/usr/bin/env python3
"""Run every item of one CI job, and fail at the end if any item failed.

    ci_run.py images            build, scan and SBOM each image of a shard
    ci_run.py govulncheck       each Go module
    ci_run.py go-services       go vet and go build for each platform service
    ci_run.py terraform         fmt, init and validate for each root

govulncheck reads the exceptions registry, `.trivyignore.yaml`. A module with
no accepted GO- entry is scanned as usual. For a module with one, the verdict
comes from govulncheck's JSON: every called finding needs an entry for that
module, and every entry needs its finding. The plain run, whose text shows the
traces, has to list the same findings.

ITEMS is a JSON list. Result files go under OUT. A failed command, a killed
one, a missing tool or a result file that was not written fails that item only:
the next one still runs. The step output says which result files exist, so that
the workflow uploads each one.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from datetime import date
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
TIMEOUT = 45 * 60
# govulncheck's exit codes in text mode: 0 nothing found, 3 findings.
FINDINGS = 3


class Failed(Exception):
    pass


def run(*command, cwd=None, ok=(0,), stdout=None, show=False):
    print("$ " + " ".join(command), flush=True)
    try:
        done = subprocess.run(command, cwd=cwd, timeout=TIMEOUT, stdout=stdout, text=True)
    except (OSError, subprocess.SubprocessError) as exc:
        raise Failed(f"{command[0]} did not run ({type(exc).__name__})") from exc
    # Output that was captured to be read still belongs in the log.
    if show:
        print(done.stdout, end="", flush=True)
    if done.returncode not in ok:
        raise Failed(f"{' '.join(command[:2])} exited with {done.returncode}")
    return done


def append(variable, text):
    path = os.environ.get(variable)
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(text + "\n")


def result(path, key):
    """The file must hold JSON. Only then is it offered for upload."""
    try:
        with open(path, encoding="utf-8") as handle:
            json.load(handle)
    except (OSError, ValueError) as exc:
        raise Failed(f"{os.path.basename(path)} is missing or is not JSON") from exc
    append("GITHUB_OUTPUT", f"{key}=true")


def collect(steps):
    """Run every step, even after one fails. Raise with all the reasons."""
    reasons = []
    for step in steps:
        try:
            step()
        except Failed as exc:
            reasons.append(str(exc))
    if reasons:
        raise Failed("; ".join(reasons))


def image(index, item):
    name, directory = item["name"], item["dir"]
    ref = f"scan/{name}:ci"
    out = Path(os.environ["OUT"]) / str(index)
    out.mkdir(parents=True, exist_ok=True)
    cache = os.path.join(os.environ.get("GITHUB_WORKSPACE", "."), ".cache", "trivy")
    trivy = ("trivy", "image", "--cache-dir", cache)
    sarif, sbom, full = (str(out / f) for f in ("image.sarif", "sbom.cdx.json", "trivy-full.json"))

    # --pull: the scan sees today's base image.
    run("docker", "build", "--pull", "-t", ref, directory)

    def alerts():
        # CRITICAL and HIGH with a fixed version: what the Security tab shows.
        run(*trivy, "--format", "sarif", "--output", sarif, "--severity", "CRITICAL,HIGH",
            "--ignore-unfixed", "--exit-code", "0", ref)
        result(sarif, f"sarif_{index}")

    def bill():
        run(*trivy, "--format", "cyclonedx", "--output", sbom, ref)
        result(sbom, f"sbom_{index}")

    def complete():
        run(*trivy, "--skip-db-update", "--ignorefile", "/dev/null", "--format", "json", "--output", full, ref)
        result(full, f"full_{index}")
        table = subprocess.run([sys.executable, str(SCRIPTS / "trivy-counts.py"), f"image {name}", full],
                               capture_output=True, text=True)
        if table.returncode != 0:
            raise Failed("trivy-counts.py failed")
        append("GITHUB_STEP_SUMMARY", table.stdout)

    append("GITHUB_OUTPUT", f"built_{index}=true")
    try:
        collect([alerts, bill, complete])
    finally:
        # Frees the image for the next one in the shard. BuildKit's cache of
        # base images and layers stays until the job ends, and the next build can
        # reuse it. A full disk would fail a build, so the job, never pass it.
        # A failure of this command changes nothing.
        subprocess.run(["docker", "rmi", ref], capture_output=True)


def accepted_findings(module):
    """The GO- entries of the registry that accept a finding in this module, by id."""
    sys.path.insert(0, str(SCRIPTS / "gates"))
    import scanner_registry as sr  # needs PyYAML, which no other kind does

    try:
        registry = sr.load(sr.DEFAULT_PATH, date.today(), missing_ok=True)
    except sr.RegistryError as exc:
        raise Failed(str(exc)) from exc
    accepted = {}
    for entry in registry.entries:
        if not sr.is_govulncheck(entry) or sr.norm_path(module) not in map(sr.norm_path, entry.paths):
            continue
        problems = [*entry.problems, *sr.module_problems(entry)]
        if problems:
            print(f"{entry.id}: this registry entry grants nothing: {'; '.join(problems)}", flush=True)
        else:
            accepted[entry.id] = entry
    return accepted


def called_findings(output):
    """The ids of the findings that govulncheck's JSON says the code calls.

    The rule is the one its text mode fails on (v1.9.0, internal/scan): a
    finding counts when the first frame of its trace names a function. JSON
    mode exits 0 whatever it found, so this is where the verdict comes from.
    """
    decoder, rest, messages = json.JSONDecoder(), output.strip(), []
    try:
        while rest:
            message, end = decoder.raw_decode(rest)
            messages.append(message)
            rest = rest[end:].lstrip()
        level = messages[0]["config"]["scan_level"]
        called = set()
        for message in messages:
            finding = message.get("finding")
            if finding is None:
                continue
            ident, frame = finding["osv"], finding["trace"][0]
            if not ident:
                raise ValueError("a finding with no id")
            if frame.get("function"):
                called.add(ident)
    except (ValueError, LookupError, TypeError, AttributeError) as exc:
        raise Failed(f"cannot read govulncheck's JSON ({type(exc).__name__})") from exc
    # At module or package level no finding names a function, so none would count.
    if level != "symbol":
        raise Failed(f"govulncheck scanned at level {level!r}, not symbol")
    return called


def judge(tool, pattern, module, accepted):
    """Fail on a called finding the registry does not accept, and on an entry with none."""
    # The plain run prints the traces. It is a second scan, so it has to name
    # the same findings as the parsed one: in text mode v1.9.0 heads each called
    # finding with "Vulnerability #N: ID".
    plain = run(tool, pattern, cwd=module, ok=(0, FINDINGS), stdout=subprocess.PIPE, show=True)
    listed = set(re.findall(r"^Vulnerability #\d+: (\S+)$", plain.stdout, re.MULTILINE))
    report = run(tool, "-format", "json", pattern, cwd=module, stdout=subprocess.PIPE)
    called = called_findings(report.stdout)
    if plain.returncode == FINDINGS and not called:
        raise Failed("govulncheck reports findings, but its JSON holds no called one")
    for ident in sorted(called & accepted.keys()):
        entry = accepted[ident]
        line = f"ACCEPTED {ident} in {module} until {entry.expired_at}: {entry.statement}"
        print(line, flush=True)
        append("GITHUB_STEP_SUMMARY", line)
    reasons = []
    if listed != called:
        reasons.append(f"the two govulncheck runs disagree: the plain run lists {sorted(listed)}, "
                       f"the JSON calls {sorted(called)}")
    if called - accepted.keys():
        reasons.append(f"called and not accepted for this module: {', '.join(sorted(called - accepted.keys()))}")
    if accepted.keys() - called:
        gone = ", ".join(sorted(accepted.keys() - called))
        reasons.append(f"{gone} no longer reported: remove the entry from .trivyignore.yaml")
    if reasons:
        raise Failed("; ".join(reasons))


def govulncheck(_, module):
    found = subprocess.run(["go", "env", "GOPATH"], capture_output=True, text=True, check=True).stdout.strip()
    # A module that only pins tools has no package of its own, and govulncheck
    # fails on an empty pattern, so it scans the tools instead.
    try:
        listed = subprocess.run(["go", "list", "./..."], cwd=module, stdout=subprocess.PIPE, text=True, timeout=TIMEOUT)
    except (OSError, subprocess.SubprocessError) as exc:
        raise Failed(f"go list did not run ({type(exc).__name__})") from exc
    if listed.returncode != 0:
        raise Failed(f"go list exited with {listed.returncode}")
    pattern = "./..." if listed.stdout.strip() else "tool"
    tool = os.path.join(found, "bin", "govulncheck")
    accepted = accepted_findings(module)
    if accepted:
        judge(tool, pattern, module, accepted)
    else:
        run(tool, pattern, cwd=module)


def go_service(_, service):
    directory = f"full-guide/examples/bookstore-platform/app/{service}"
    if not os.path.isfile(os.path.join(directory, "go.mod")):
        print(f"SKIP: {directory} has no go.mod yet (placeholder)")
        return
    run("go", "vet", "./...", cwd=directory)
    run("go", "build", "./...", cwd=directory)


def terraform(_, tree):
    chdir = f"-chdir={tree}"
    run("terraform", chdir, "fmt", "-recursive", "-check")
    # -lockfile=readonly: each root commits its .terraform.lock.hcl, and init
    # must install exactly those provider versions and hashes.
    run("terraform", chdir, "init", "-backend=false", "-input=false", "-lockfile=readonly")
    run("terraform", chdir, "validate")


KINDS = {"images": image, "govulncheck": govulncheck, "go-services": go_service, "terraform": terraform}


def label(item):
    return item["name"] if isinstance(item, dict) else item


def main(argv):
    if len(argv) != 1 or argv[0] not in KINDS:
        print(__doc__, file=sys.stderr)
        return 2
    items = json.loads(os.environ.get("ITEMS") or "[]")
    # A job with nothing to do is skipped by its `if`, so an empty list here is
    # a broken workflow.
    if not items:
        print("::error::no items, so nothing was checked")
        return 1
    failed = []
    for index, item in enumerate(items):
        print(f"::group::{label(item)}", flush=True)
        try:
            KINDS[argv[0]](index, item)
            verdict = "passed"
        except Exception as exc:  # whatever it was, the next item still runs
            verdict = "FAILED"
            failed.append((label(item), str(exc) if isinstance(exc, Failed) else repr(exc)))
        print("::endgroup::", flush=True)
        print(f"{label(item)}: {verdict}", flush=True)
    if not failed:
        print(f"all {len(items)} passed")
        return 0
    lines = [f"FAILED: {len(failed)} of {len(items)}", "", *[f"- {name}: {why}" for name, why in failed]]
    print("\n".join(lines))
    print(f"::error::failed: {', '.join(name for name, _ in failed)}")
    append("GITHUB_STEP_SUMMARY", "\n".join(lines))
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
