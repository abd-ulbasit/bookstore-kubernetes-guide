#!/usr/bin/env python3
"""Prepare and check the labs of the guide.

    make lab-list               the chapters that have a file here
    make lab-start CH=02.03     bring a kind cluster to the lab's first step
    make lab-check CH=02.03     check the result of the lab

One small file per chapter, such as 02.03.ini, says what the lab needs and how
its result shows. README.md in this directory explains both commands and the
file format. A chapter's commands and manifests are never copied into these
files: `block` and `save` read them from the chapter itself.

Every command runs with a kubeconfig that holds one cluster, the guide's own
kind cluster, so nothing here can reach another one.

Python 3.8 or newer, no packages. Exit codes: 0 done, or every check passed;
1 a check did not pass; 2 nothing could be prepared or checked.
"""

from __future__ import annotations

import base64
import configparser
import contextlib
import json
import os
import re
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
GUIDE = HERE.parents[1]  # full-guide/, the directory every chapter works from
KIND_CONFIG = "examples/security-lab/kind/cluster-restricted-default.yaml"  # chapter 00.07
APP = "examples/bookstore/app"
MANAGED = "app.kubernetes.io/managed-by=lab-check"
METRICS_SERVER_GOES = "uninstall metrics-server metrics-server"  # the line of `clean` and `undo`
OUTPUT_MARKER = "<!-- gate: output -->"
VALUE = re.compile(r"\{([a-z][a-z0-9_]*)\}")  # a name from [values] in a check
# The kind of object, not a name that holds the word, such as secret-lister.
SECRET = re.compile(r"(?<![\w-])secrets?(?![\w-])")
SETTLE_SECONDS = 15  # a check that does not match is repeated this long: a cluster converges


class Stop(Exception):
    """Nothing more can be done. The message goes to the reader."""


# --- The chapter: its headings and its code blocks. --------------------------


@dataclass
class Fence:
    lang: str
    body: str
    heading: int  # index into Chapter.headings
    line: int


class Chapter:
    """A chapter's Markdown, read for the parts a lab file points at."""

    def __init__(self, path: Path):
        self.path = path
        self.name = path.name
        self.headings: list[tuple[int, str]] = []  # (level, text)
        self.fences: list[Fence] = []
        opened, previous = None, ""
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            fence = re.match(r"^(\s*)(`{3,}|~{3,})\s*([\w-]*)", line)
            if opened:
                if fence and fence.group(2).startswith(opened[0]) and not fence.group(3):
                    if opened[4] != OUTPUT_MARKER:
                        self.fences.append(Fence(opened[1], "\n".join(opened[2]) + "\n",
                                                 len(self.headings) - 1, opened[3]))
                    opened, previous = None, line
                else:
                    opened[2].append(line)
                continue
            if fence:
                opened = (fence.group(2), fence.group(3), [], number, previous.strip())
                continue
            heading = re.match(r"^(#{1,6}) +(.*?)\s*$", line)
            if heading:
                self.headings.append((len(heading.group(1)), heading.group(2)))
            if line.strip():
                previous = line

    @property
    def title(self) -> str:
        return re.sub(r"^\d+[.:] +", "", self.headings[0][1])

    def step(self, label: str) -> int:
        """The one heading that starts with label, such as `3.` or `Step 7a`."""
        found = [i for i, (_, text) in enumerate(self.headings)
                 if text.startswith(label) and not text[len(label):len(label) + 1].isalnum()]
        if len(found) != 1:
            raise Stop(f"{self.name}: {len(found)} headings start with {label!r}, and a lab file needs exactly one")
        return found[0]

    def step_text(self, label: str) -> str:
        return self.headings[self.step(label)][1]

    def _one(self, text: str, langs: tuple[str, ...]) -> Fence:
        found = [f for f in self.fences if f.lang in langs and text in f.body]
        if len(found) != 1:
            raise Stop(f"{self.name}: {len(found)} {langs[0]} blocks hold {text!r}, and a lab file needs exactly one")
        return found[0]

    def block(self, text: str) -> Fence:
        """The one shell block that holds text."""
        return self._one(text, ("sh", "bash", "shell"))

    def yaml(self, texts: list[str]) -> str:
        """The YAML the chapter shows, one block for each text, as one file."""
        return "---\n".join(self._one(text, ("yaml", "yml", "json")).body for text in texts)

    def sections(self, first: str, last: str) -> list[Fence]:
        """Every shell block from the first step's heading to the end of the last step."""
        begin, end = self.step(first), self.step(last)
        level = self.headings[end][0]
        while end + 1 < len(self.headings) and self.headings[end + 1][0] > level:
            end += 1
        return [f for f in self.fences if begin <= f.heading <= end and f.lang in ("sh", "bash", "shell")]


# --- The lab files. ----------------------------------------------------------

LAB_KEYS = {"chapter", "after", "cluster", "kind-config", "fresh", "images", "begin", "measured", "note"}
STEP_KEYS = {"start", "leaves", "clean", "undo"}
CHECK_KEYS = {"step", "hint", "expect", "get", "lookup", "request", "from", "labels", "node", "body", "distinct",
              "resolve", "ca", "insecure", "repeat", "parallel", "reuse", "grpc", "pad", "timeout"}
PROOF_KEYS = {"walk", "directory", "break", "fails"}


@dataclass
class Check:
    name: str
    options: dict

    def __getattr__(self, key):  # check.request, check.step, ... "" when the file does not set it
        if key.startswith("__"):
            raise AttributeError(key)
        return self.options.get(key, "")


@dataclass
class Lab:
    id: str
    chapter: Chapter
    options: dict
    files: dict = field(default_factory=dict)
    steps: dict = field(default_factory=dict)
    values: dict = field(default_factory=dict)
    checks: list = field(default_factory=list)
    proof: dict = field(default_factory=dict)

    @property
    def cluster(self) -> str:
        return self.options.get("cluster", "bookstore")

    @property
    def config(self) -> str:
        return self.options.get("kind-config", KIND_CONFIG)

    @property
    def config_text(self) -> str:
        return self.yaml(self.config) if self.config in self.files else (GUIDE / self.config).read_text(encoding="utf-8")

    @property
    def nodes(self) -> int:
        """How many nodes the lab's kind config makes. Labs that differ here cannot share a cluster."""
        return len(re.findall(r"^[ \t]*-[ \t]*\{?[ \t]*role:", self.config_text, re.M)) or 1

    @property
    def ports(self) -> set[str]:
        """The node ports that the lab's kind config publishes on your machine."""
        return set(re.findall(r"containerPort:[ \t]*(\d+)", self.config_text))

    @property
    def host_ports(self) -> list[str]:
        """The ports of your machine that the lab's kind config takes."""
        return re.findall(r"hostPort:[ \t]*(\d+)", self.config_text)

    @property
    def images(self) -> list[str]:
        return self.options.get("images", "").split()

    @property
    def begin(self) -> str:
        return self.chapter.step_text(self.options["begin"])

    def yaml(self, name: str) -> str:
        if name not in self.files:
            raise Stop(f"{self.id}.ini: [files] does not name {name}")
        return self.chapter.yaml(lines(self.files[name])).replace("<repo>", str(GUIDE.parent))


def lines(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip()]


def lab_ids(folder: Path = HERE) -> list[str]:
    return sorted(p.stem for p in folder.glob("*.ini"))


def find_chapter(chapter_id: str) -> Path | None:
    part, _, number = chapter_id.partition(".")
    found = sorted(GUIDE.glob(f"{part}-*/{number}-*.md")) if number else []
    return found[0] if found else None


def load(chapter_id: str, folder: Path = HERE) -> Lab:
    if not re.fullmatch(r"\d\d\.\d\d", chapter_id or ""):
        raise Stop("Name one chapter, for example: make lab-start CH=02.03. `make lab-list` shows which ones there are.")
    path = folder / f"{chapter_id}.ini"
    if not path.is_file():
        chapter = find_chapter(chapter_id)
        if chapter is None:
            raise Stop(f"The guide has no chapter {chapter_id}.")
        raise Stop(f"Chapter {chapter_id} ({Chapter(chapter).title}) has no lab-start and lab-check. "
                   "Follow the chapter's own text. `make lab-list` shows the chapters that have them.")
    return parse(chapter_id, path)


def parse(chapter_id: str, path: Path) -> Lab:
    ini = configparser.ConfigParser(interpolation=None, delimiters=("=",), comment_prefixes=("#",),
                                    empty_lines_in_values=False)
    ini.optionxform = str  # file names and values keep their case
    try:
        ini.read_string(path.read_text(encoding="utf-8"), source=path.name)
    except configparser.Error as exc:
        raise Stop(f"{path.name}: {exc}") from exc

    def section(name: str, allowed: set[str] | None = None) -> dict:
        options = dict(ini.items(name)) if ini.has_section(name) else {}
        unknown = sorted(set(options) - allowed) if allowed is not None else []
        if unknown:
            raise Stop(f"{path.name}: [{name}] does not know {', '.join(unknown)}")
        return options

    options = section("lab", LAB_KEYS)
    for key in ("chapter", "begin"):
        if key not in options:
            raise Stop(f"{path.name}: [lab] needs `{key}`")
    lab = Lab(chapter_id, Chapter(GUIDE / options["chapter"]), options, section("files"),
              section("steps", STEP_KEYS), section("values"), [], section("proof", PROOF_KEYS))
    for name in ini.sections():
        if name.startswith("check "):
            lab.checks.append(Check(name[len("check "):].strip(), section(name, CHECK_KEYS)))
        elif name not in ("lab", "files", "steps", "values", "proof"):
            raise Stop(f"{path.name}: unknown section [{name}]")
    for check in lab.checks:
        validate(lab, check, path.name)
    for name, query in lab.values.items():
        # The one thing read from a Secret is a certificate, which is public.
        if SECRET.search(query) and r"{.data.tls\.crt}" not in query:
            raise Stop(f"{path.name}: the value {name} would read a Secret")
    return lab


def validate(lab: Lab, check: Check, where: str) -> None:
    kinds = [k for k in ("get", "lookup", "request") if check.options.get(k)]
    if len(kinds) != 1:
        raise Stop(f"{where}: check {check.name!r} needs exactly one of get, lookup and request")
    for key in ("step", "hint", "expect"):
        if key not in check.options:
            raise Stop(f"{where}: check {check.name!r} needs `{key}`")
    if kinds != ["get"] and not check.options.get("from"):
        raise Stop(f"{where}: check {check.name!r} needs `from`, the namespace it asks from")
    if SECRET.search(check.options.get("get", "")):
        raise Stop(f"{where}: check {check.name!r} would print a Secret")
    lab.chapter.step(check.step)


def ancestors(lab: Lab, folder: Path = HERE) -> list[Lab]:
    """The labs this one builds on, the first one first."""
    chain: list[Lab] = []
    while lab.options.get("after"):
        lab = load(lab.options["after"], folder)
        if lab.id in [seen.id for seen in chain]:
            raise Stop(f"{lab.id}.ini: `after` runs in a circle")
        chain.insert(0, lab)
    return chain


# --- Steps: each line of a lab file becomes shell text. ----------------------


@dataclass
class Step:
    label: str
    script: str = ""
    file: tuple | None = None  # (name, content) for `save`


def compile_steps(lab: Lab, text: str) -> list[Step]:
    """Turn the lines of start, leaves, clean, undo and walk into commands.

    kubectl ARGS            the command as written
    block [CH] "TEXT"       the chapter's shell block that holds TEXT
    save [CH] FILE...       the YAML that [files] names, written to full-guide/
    sections "A" "B"        every shell block from step A to the end of step B
    skip "TEXT"             after `sections`: leave out the block that holds TEXT
    uninstall NAME NS       a Helm release, when it is there
    """
    steps: list[Step] = []
    for line in lines(text):
        try:
            verb, *args = shlex.split(line)
        except ValueError as exc:
            raise Stop(f"{lab.id}.ini: {line!r}: {exc}") from exc
        if verb == "kubectl":
            steps.append(Step(line, line + "\n"))
            continue
        source = lab
        if verb in ("block", "save") and args and re.fullmatch(r"\d\d\.\d\d", args[0]):
            source = load(args.pop(0))
        if verb == "block" and len(args) == 1:
            fence = source.chapter.block(args[0])
            steps.append(Step(f"{source.id}, {source.chapter.headings[fence.heading][1]}", fence.body))
        elif verb == "save" and args:
            steps += [Step(f"write {name}", file=(name, source.yaml(name))) for name in args]
        elif verb == "sections" and len(args) == 2:
            for fence in lab.chapter.sections(*args):
                steps.append(Step(lab.chapter.headings[fence.heading][1], fence.body))
        elif verb == "skip" and len(args) == 1:
            kept = [s for s in steps if args[0] not in s.script]
            if len(kept) != len(steps) - 1:
                raise Stop(f"{lab.id}.ini: `skip` needs exactly one block with {args[0]!r}")
            steps = kept
        elif verb == "uninstall" and len(args) == 2:
            name, namespace = map(shlex.quote, args)
            steps.append(Step(line, f'if [ -n "$(kubectl get secret -n {namespace} -l owner=helm,name={name} -o name)" ]\n'
                                    f"then helm uninstall {name} -n {namespace} --wait --timeout 120s; fi\n"))
        else:
            raise Stop(f"{lab.id}.ini: cannot read the step {line!r}")
    return steps


# --- Commands. ---------------------------------------------------------------


def run(args: list[str], env=None, stdin: str | None = None, timeout: float | None = None):
    """Run a command and return the result; never raises for an exit code."""
    try:
        return subprocess.run(args, env=env, input=stdin if stdin is not None else "", cwd=GUIDE, timeout=timeout,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
    except subprocess.TimeoutExpired as exc:
        return subprocess.CompletedProcess(args, 124, exc.stdout or "", "timed out")


def need(*tools: str) -> None:
    missing = [tool for tool in tools if not shutil.which(tool)]
    if missing:
        raise Stop(f"Not installed: {', '.join(missing)}. Chapter 00.07 installs the tools for the local cluster.")


def took(seconds: float) -> str:
    return f"{int(seconds) // 60} min {int(seconds) % 60} s" if seconds >= 60 else f"{int(seconds)} s"


class Progress:
    """One line per stage, with the time it took. The commands' output goes to a log."""

    def __init__(self, name: str):
        self.name, self.log, self.env = name, None, None

    def note(self, text: str) -> None:
        if self.log is None:  # made with the first line, readable by the user alone
            handle, path = tempfile.mkstemp(prefix=f"{self.name}-", suffix=".log")
            os.close(handle)
            self.log = Path(path)
        with self.log.open("a", encoding="utf-8") as handle:
            handle.write(text)

    def done(self) -> None:
        """The log is for a step that failed."""
        if self.log:
            self.log.unlink()

    def do(self, label: str, args: list[str], tolerate=None) -> str:
        label = label if len(label) <= 88 else label[:85] + "..."
        began = time.monotonic()
        if sys.stdout.isatty():
            print(f"  ...    {label}", end="\r", flush=True)
        result = run(args, env=self.env)
        output = result.stdout + result.stderr
        self.note(f"\n== {label}\n{output}")
        if result.returncode and not (tolerate and tolerate(result.stderr)):
            print(f"  failed {label}")
            tail = "\n".join("    " + line for line in output.splitlines()[-15:])
            raise Stop(f"{tail}\nThe step above failed. The full output is in {self.log}")
        print(f"  {took(time.monotonic() - began):>6} {label}", flush=True)
        return result.stdout


# --- The cluster: the guide's own, or nothing. -------------------------------


def kind_clusters() -> list[str]:
    result = run(["kind", "get", "clusters"])
    if result.returncode:
        raise Stop(f"kind cannot list its clusters. Is Docker running?\n{result.stderr.strip()}")
    return result.stdout.split()


@contextlib.contextmanager
def only(cluster: str):
    """An environment whose kubeconfig holds this kind cluster and no other."""
    result = run(["kind", "get", "kubeconfig", "--name", cluster])
    if result.returncode:
        raise Stop(f"kind has no kubeconfig for {cluster}: {result.stderr.strip()}")
    with tempfile.TemporaryDirectory(prefix="lab-") as folder:  # mode 0700
        path = Path(folder, "kubeconfig")
        path.touch(mode=0o600)
        path.write_text(result.stdout, encoding="utf-8")
        env = {**os.environ, "KUBECONFIG": str(path)}
        if run(["kubectl", "get", "--raw=/readyz", "--request-timeout=20s"], env=env).returncode:
            raise Stop(f"The kind cluster {cluster} does not answer. If Docker was restarted, wait a minute and try again, "
                       f"or start its node: docker start {cluster}-control-plane\n"
                       f"To begin with a new one: kind delete cluster --name {cluster}")
        yield env


def current_context() -> tuple[str, dict]:
    """The reader's current context and the API server behind each context."""
    result = run(["kubectl", "config", "view", "-o", "json"])
    config = json.loads(result.stdout or "{}") if result.returncode == 0 else {}
    servers = {c["name"]: c["cluster"].get("server", "") for c in config.get("clusters") or []}
    return (config.get("current-context") or "",
            {c["name"]: servers.get(c["context"].get("cluster"), "") for c in config.get("contexts") or []})


def guard(cluster: str, env: dict, guide_clusters: set[str]) -> None:
    """Refuse when plain kubectl, which the chapters use, would reach something else."""
    wanted = f"kind-{cluster}"
    context, servers = current_context()
    server = run(["kubectl", "config", "view", "--minify", "-o", "jsonpath={.clusters[0].cluster.server}"], env=env).stdout
    if wanted in servers and servers[wanted] != server:
        raise Stop(f"Refusing to continue. Your kubeconfig has a context {wanted}, and it does not point at the local "
                   f"kind cluster {cluster}.\nNothing was changed. To write the right one: "
                   f"kind export kubeconfig --name {cluster}")
    if context == wanted:
        return
    if context and context not in {f"kind-{name}" for name in guide_clusters}:
        raise Stop(f"Refusing to continue. kubectl points at the context {context!r}, which is not the guide's own kind "
                   f"cluster.\nThis command never touches another cluster, but the chapter's commands would go there. "
                   f"Nothing was changed.\nSwitch first, then run it again: kubectl config use-context {wanted}")
    if wanted not in servers:
        raise Stop(f"Your kubeconfig has no context {wanted}. Write it, then run this again: "
                   f"kind export kubeconfig --name {cluster}")
    run(["kubectl", "config", "use-context", wanted])
    print(f"kubectl now points at {wanted}" + (f" (it was {context})." if context else "."))


# --- lab-start. --------------------------------------------------------------


def nothing_there(stderr: str) -> bool:
    """True when a delete failed only because the kind of object is not installed."""
    known = ("the server doesn't have a resource type", "no matches for kind", "ensure CRDs are installed first",
             "not found")
    problems = [line for line in stderr.splitlines() if line.strip() and not line.startswith("Warning:")]
    return all(any(text in line for text in known) for line in problems)


def start(chapter_id: str) -> int:
    lab = load(chapter_id)
    chain = [*ancestors(lab), lab]
    work = [(member, step) for member in chain
            for part in (("start", "leaves") if member is not lab else ("start",))
            for step in compile_steps(member, member.steps.get(part, ""))]
    need("docker", "kind", "kubectl")
    need(*[tool for tool in ("helm", "openssl") if any(f"{tool} " in step.script for _, step in work)])
    print(f"Chapter {lab.id}, {lab.chapter.title}")
    if lab.options.get("measured"):
        print(f"Expect about {lab.options['measured']}.")
    began = time.monotonic()
    progress = Progress(f"lab-start-{lab.id}")

    fresh = lab.cluster not in kind_clusters()
    if fresh or lab.options.get("fresh"):
        ports_free(lab)
    if not fresh and lab.options.get("fresh"):
        with only(lab.cluster) as env:
            guard(lab.cluster, env, {load(i).cluster for i in lab_ids()})
            used = in_use(env)
        if used:
            print(f"This lab needs a new cluster, and {lab.cluster} has been used ({', '.join(used)}). "
                  "It is made again, and everything in it goes.")
            progress.do(f"delete the kind cluster {lab.cluster}", ["kind", "delete", "cluster", "--name", lab.cluster])
            fresh = True
    if not fresh:
        same_size(lab)
    if fresh:
        before, _ = current_context()
        config = lab.config
        with tempfile.TemporaryDirectory(prefix="lab-") as folder:
            if config in lab.files:  # the chapter prints its own cluster
                Path(folder, config).write_text(lab.yaml(config), encoding="utf-8")
                config = str(Path(folder, config))
            progress.do(f"create the kind cluster {lab.cluster}",
                        ["kind", "create", "cluster", "--name", lab.cluster, "--config", config, "--wait", "180s"])
        if before and before != f"kind-{lab.cluster}":
            print(f"         kubectl pointed at {before} and now points at kind-{lab.cluster}. "
                  f"To go back: kubectl config use-context {before}")
    with only(lab.cluster) as env:
        everyone = [load(i) for i in lab_ids()]
        if not fresh:
            guard(lab.cluster, env, {other.cluster for other in everyone})
        progress.env = env
        if not fresh:
            for other, step in to_remove(lab, chain, everyone):
                remove(other, step, progress)
        images = list(dict.fromkeys(name for member in chain for name in member.images))
        for name in images:
            progress.do(f"build bookstore/{name}:dev", ["docker", "build", "-t", f"bookstore/{name}:dev", f"{APP}/{name}"])
        if images:
            progress.do("load the images into the cluster", ["kind", "load", "docker-image", "--name", lab.cluster,
                                                             *[f"bookstore/{name}:dev" for name in images]])
        files = []
        for member, step in work:
            if step.file:
                (GUIDE / step.file[0]).write_text(step.file[1], encoding="utf-8")
                files.append(step.file[0])
                continue
            progress.do(step.label, ["bash", "-c", "set -eo pipefail\n" + step.script])
        print(f"\nReady after {took(time.monotonic() - began)}. In kind-{lab.cluster}:")
        print(inventory(env))
    others = sorted({o.cluster for o in everyone} & set(kind_clusters()) - {lab.cluster})
    if others:
        print(f"  also running: {', '.join(others)} (to delete one: kind delete cluster --name NAME)")
    if files:
        print(f"Written to full-guide/, where the chapter expects them: {', '.join(files)}")
    progress.done()
    print(f"\nWork in full-guide/. Begin at \"{lab.begin}\"\n  in full-guide/{lab.options['chapter']}")
    if lab.options.get("note"):
        print("  " + " ".join(lab.options["note"].split()))
    if lab.checks:
        print(f"Then check your work: make lab-check CH={lab.id}")
    return 0


def ports_free(lab: Lab) -> None:
    """Stop before anything is deleted or created if something else answers on a port that the new cluster takes.

    A cluster of the lab's own name does not count: it goes first, and its ports with it.
    """
    if not lab.host_ports:
        return
    listed = run(["docker", "port", f"{lab.cluster}-control-plane"]).stdout
    own = set(re.findall(r":(\d+)$", listed, re.M))
    busy = [port for port in lab.host_ports if port not in own and answers(int(port))]
    if busy:
        raise Stop(f"Something on your machine already uses port {' and port '.join(busy)}, and the cluster of chapter "
                   f"{lab.id} needs it. Nothing was changed.\nTo find a container that has it: "
                   f"docker ps --filter publish={busy[0]}\nTo find another program: "
                   f"sudo lsof -nP -iTCP:{busy[0]} -sTCP:LISTEN\nStop it, then run: make lab-start CH={lab.id}")


def answers(port: int) -> bool:
    with contextlib.suppress(OSError), socket.create_connection(("127.0.0.1", port), timeout=2):
        return True
    return False


def same_size(lab: Lab) -> None:
    """Refuse a cluster of another shape: the lab's steps would not work on it, and only the reader may delete it.

    The shape is the number of nodes and, among the labs that share this
    cluster's name and that number, the ports that one of their configs
    publishes. A cluster for one node with ports, as chapter 02.04 has the
    reader make it, is fine for the labs of one node.
    """
    result = run(["kind", "get", "nodes", "--name", lab.cluster])
    have, want = len(result.stdout.split()), lab.nodes
    if result.returncode or have != want:
        raise Stop(f"The kind cluster {lab.cluster} has {have} node(s), and chapter {lab.id} needs {want}. "
                   "Nothing was changed.\nTo replace it, which removes everything in it: "
                   f"kind delete cluster --name {lab.cluster}\nThen run: make lab-start CH={lab.id}")
    known = set().union(*(other.ports for other in map(load, lab_ids())
                          if (other.cluster, other.nodes) == (lab.cluster, lab.nodes)))
    if not known:
        return
    listed = run(["docker", "port", f"{lab.cluster}-control-plane"]).stdout
    have_ports = set(re.findall(r"^(\d+)/tcp ->", listed, re.M)) & known
    if have_ports != lab.ports:
        raise Stop(f"The kind cluster {lab.cluster} publishes the node ports {', '.join(sorted(have_ports)) or 'of no lab'}, "
                   f"and chapter {lab.id} needs {', '.join(sorted(lab.ports)) or 'a cluster without them'}. "
                   "Nothing was changed.\nTo replace it, which removes everything in it: "
                   f"kind delete cluster --name {lab.cluster}\nThen run: make lab-start CH={lab.id}")


def in_use(env: dict) -> list[str]:
    """The namespaces that a new kind cluster does not have."""
    names = run(["kubectl", "get", "namespaces", "-o", "name"], env=env).stdout.split()
    new = {"default", "kube-node-lease", "kube-public", "kube-system", "local-path-storage"}
    return sorted({name.split("/")[-1] for name in names} - new)


def to_remove(lab: Lab, chain: list[Lab], everyone: list[Lab]) -> list[tuple[Lab, Step]]:
    """What a start removes from a cluster that has been used, the last lab first.

    Only labs whose kind config has as many nodes count: no other lab can have
    run on this cluster, and its `undo` could remove what this one builds on.

    Every lab on the cluster loses what only that lab needs (`clean`), also the
    ones before this one: the Ingress of 02.04 must not be there in 02.05. The
    labs before this one keep the rest, and all others lose that too (`undo`).

    metrics-server goes before everything else, whichever lab says so: while
    its API does not answer, as chapter 06.01 leaves it, no namespace can be
    deleted, and the removal of another lab would wait for ever.
    """
    kept = {member.id for member in chain if member.id != lab.id}
    work = [(other, step) for other in reversed(everyone) if (other.cluster, other.nodes) == (lab.cluster, lab.nodes)
            for part in (("clean",) if other.id in kept else ("clean", "undo"))
            for step in compile_steps(other, other.steps.get(part, ""))]
    return sorted(work, key=lambda item: item[1].label != METRICS_SERVER_GOES)  # a stable sort


def remove(lab: Lab, step: Step, progress: Progress) -> None:
    script = step.script
    if script.startswith("kubectl delete "):
        script = script.rstrip("\n") + " --ignore-not-found\n"
    result = run(["bash", "-c", "set -eo pipefail\n" + script], env=progress.env)
    progress.note(f"\n== remove what {lab.id} left: {step.label}\n{result.stdout}{result.stderr}")
    if result.returncode and not nothing_there(result.stderr):
        raise Stop(f"{result.stderr.strip()}\nCould not remove what {lab.id} left: {step.label}")
    for line in result.stdout.splitlines():
        if " deleted" in line or line.startswith("release ") or line.endswith(" unlabeled"):
            print(f"         removed, left by {lab.id}: {line.replace(' deleted', '')}")


def inventory(env: dict) -> str:
    """The workloads in the cluster, one line per namespace."""
    result = run(["kubectl", "get", "deployments,statefulsets", "-A", "-o", "json"], env=env)
    spaces: dict = {}
    for item in json.loads(result.stdout or '{"items": []}')["items"]:
        space = item["metadata"]["namespace"]
        if space not in ("kube-system", "local-path-storage"):
            ready = item["status"].get("readyReplicas", 0)
            spaces.setdefault(space, []).append(f"{item['metadata']['name']} {ready}/{item['spec']['replicas']}")
    if not spaces:
        return "  an empty cluster: only what Kubernetes itself runs"
    return "\n".join(f"  {space}: {', '.join(names)}" for space, names in sorted(spaces.items()))


# --- lab-check. --------------------------------------------------------------

MARK = re.compile(r"\n?@@(\d{3}) (\d+)@@\n")
CURL_EXITS = {6: "unknown name", 7: "connection refused", 28: "no answer", 60: "certificate not accepted"}


def status(code: str, exit_code: str) -> str:
    """One word for what curl saw: 200, `no answer`, `connection refused`, ..."""
    if code != "000":
        return code if exit_code == "0" else f"{code}, then cut off"
    return CURL_EXITS.get(int(exit_code), f"no HTTP answer (curl exit {exit_code})")


def tally(words: list[str]) -> str:
    """`200`, or `200 x5, 503 x15` when the answers differ."""
    counts = Counter(words)
    if len(counts) == 1:
        return next(iter(counts))
    return ", ".join(f"{word} x{count}" for word, count in sorted(counts.items()))


def curl_args(check: Check, ca_path: str = "") -> list[str]:
    number = int(check.parallel or check.repeat or 1)
    url = check.request + "x" * int(check.pad or 0)
    args = ["curl", "-sS", "--max-time", check.timeout or "4", "-w", "\n@@%{http_code} %{exitcode}@@\n"]
    if check.resolve:
        args += ["--resolve", check.resolve]
    if ca_path:
        args += ["--cacert", ca_path]
    if check.insecure:
        args += ["--insecure"]
    if check.parallel:
        args += ["--parallel", "--parallel-immediate", "--parallel-max", check.parallel]
    elif number > 1 and not check.reuse:
        args += ["-H", "Connection: close"]  # a new connection for every request
    if check.grpc:  # one call with an empty message: a 5-byte frame of zeros
        args += ["--http2-prior-knowledge", "-H", "Content-Type: application/grpc", "-H", "TE: trailers",
                 "--data-binary", "@/tmp/empty-message"]
    return args + [url] * number


def judge(check: Check, output: str) -> tuple[bool, str]:
    """Read curl's output. Returns (passed, what was found)."""
    parts = MARK.split(output)
    words = [status(*pair) for pair in zip(parts[1::3], parts[2::3])]
    if not words:
        return False, "the request could not be sent: " + (output.strip().splitlines() or ["no output"])[-1][:120]
    bodies = parts[0:-1:3]
    found, passed = tally(words), tally(words) == check.expect
    if check.body and passed and not all(re.search(check.body, body) for body in bodies):
        text = " ".join(bodies[0].split())
        return False, f"{found}, with the body {text[:80]!r}"
    if check.distinct:
        names = {re.sub(r"[^\w .:-]", "", body).strip() for body in bodies}
        found += f", from {len(names)} different backend{'s' if len(names) != 1 else ''}"
        passed = passed and len(names) == int(check.distinct)
    return passed, found


def expectation(check: Check) -> str:
    text = check.expect or "nothing"
    if check.body:
        text += f", with a body that holds {check.body!r}"
    if check.distinct:
        text += f", from {check.distinct} different backends"
    return text


def query_args(query: str) -> list[str]:
    """`-o` comes last in a query, and all that follows it is one argument, so
    a jsonpath needs no quotes."""
    what, _, output = query.partition(" -o ")
    return what.split() + (["-o", output.strip()] if output else [])


def same_words(one: str, other: str) -> bool:
    return sorted(one.split()) == sorted(other.split())


class Probes:
    """Short-lived Pods, one for each place a check asks from."""

    def __init__(self, env: dict):
        self.env, self.pods, self.problems = env, {}, {}
        result = run(["kubectl", "create", "--dry-run=client", "-o", "json", "-f", str(HERE / "probe.yaml")], env=env)
        if result.returncode:
            raise Stop(f"The cluster does not answer: {result.stderr.strip()}")
        self.template = json.loads(result.stdout)
        self.image = self.template["spec"]["containers"][0]["image"]

    @staticmethod
    def place(check: Check) -> tuple:
        return check.options.get("from", ""), check.labels, check.node

    def open(self, places: list[tuple]) -> None:
        # What a killed check left: its Pods ended by themselves and are Failed now.
        run(["kubectl", "delete", "pods", "-A", "-l", MANAGED, "--field-selector=status.phase=Failed"], env=self.env)
        for place in dict.fromkeys(places):
            namespace, labels, node = place
            pod = json.loads(json.dumps(self.template))
            name = f"lab-check-{secrets.token_hex(3)}"
            pod["metadata"].update(name=name, namespace=namespace)
            pod["metadata"]["labels"].update(pair.split("=", 1) for pair in labels.split())
            if node:
                pod["spec"]["nodeName"] = node
            result = run(["kubectl", "create", "-f", "-"], env=self.env, stdin=json.dumps(pod))
            if result.returncode:
                self.problems[place] = short_error(result.stderr)
            else:
                self.pods[place] = name
        for place, name in list(self.pods.items()):
            result = run(["kubectl", "wait", f"pod/{name}", "-n", place[0], "--for=jsonpath={.status.phase}=Running",
                          "--timeout=120s"], env=self.env)
            if result.returncode:
                self.problems[place] = f"the probe Pod did not start in {place[0]}: {short_error(result.stderr)}"
        if self.pods:
            time.sleep(2)  # let the CNI learn the new Pods before a request is judged

    def close(self) -> None:
        for (namespace, _, _), name in self.pods.items():
            run(["kubectl", "delete", "pod", name, "-n", namespace, "--ignore-not-found", "--grace-period=1"], env=self.env)

    def sh(self, place: tuple, args: list[str], timeout: float):
        return run(["kubectl", "exec", self.pods[place], "-n", place[0], "-c", "probe", "--", *args],
                   env=self.env, timeout=timeout)


def short_error(stderr: str) -> str:
    if "array index out of bounds" in stderr:  # `.items[0]` of an empty list: kubectl goes on to print the list
        return "nothing matches yet"
    text = (stderr.strip().splitlines() or ["no output"])[-1]
    text = re.sub(r"^(error: |Error from server( \(\w+\))?: )+", "", text)
    return re.sub(r'^error when creating "STDIN": ', "", text)[:200]


class Checker:
    def __init__(self, lab: Lab, env: dict, probes: Probes):
        self.lab, self.env, self.probes = lab, env, probes
        self.deadline = time.monotonic() + SETTLE_SECONDS

    def kubectl_get(self, query: str) -> tuple[bool, str]:
        result = run(["kubectl", "get", *query_args(query)], env=self.env, timeout=30)
        if result.returncode:
            return False, short_error(result.stderr)
        return True, " ".join(result.stdout.split())

    def fill(self, text: str) -> str:
        """Replace {name} with the value of that name, read from the cluster now."""
        def value(match):
            name = match.group(1)
            if name not in self.lab.values:
                return match.group(0)
            known, found = self.kubectl_get(self.lab.values[name])
            if not known or not found:
                raise LookupError(found or f"{name.replace('_', ' ')} is not there")
            return found
        return VALUE.sub(value, text)

    def shown(self, check: Check) -> Check:
        """The check as the reader sees it when it could not run: with values, or their names."""
        try:
            expect = self.fill(check.expect)
        except LookupError:
            expect = VALUE.sub(lambda match: f"the {match.group(1).replace('_', ' ')}", check.expect)
        return Check(check.name, {**check.options, "expect": expect})

    def attempt(self, check: Check, index: int) -> tuple[bool, str, Check]:
        place = Probes.place(check)
        if place in self.probes.problems:
            return False, self.probes.problems[place], self.shown(check)
        try:
            check = Check(check.name, {key: self.fill(value) for key, value in check.options.items()})
        except LookupError as exc:
            return False, str(exc), self.shown(check)
        if check.get:
            known, found = self.kubectl_get(check.get)
            if check.body:  # output that no two clusters share, such as a trace
                return known and bool(re.search(check.body, found)), found[:200] or "nothing", check
            return known and same_words(found, check.expect), found or "nothing", check
        if check.lookup:
            result = self.probes.sh(place, ["getent", "ahostsv4", check.lookup], 30)
            addresses = " ".join(sorted({line.split()[0] for line in result.stdout.splitlines() if line.strip()}))
            found = addresses or ("no such name" if result.returncode == 2 else short_error(result.stderr))
            return same_words(found, check.expect), found, check
        return (*self.request(check, place, index), check)

    def request(self, check: Check, place: tuple, index: int) -> tuple[bool, str]:
        timeout = 20 + float(check.timeout or 4) * (1 if check.parallel else int(check.repeat or 1))
        if place[0] == "outside":  # a client on the Docker network, not in the cluster
            result = run(["docker", "run", "--rm", "--network", "kind", "--read-only", "--cap-drop", "ALL",
                          "--security-opt", "no-new-privileges", "--user", "100:101", "--memory", "64m",
                          self.probes.image, *curl_args(check)], timeout=timeout + 60)
            return judge(check, result.stdout or result.stderr)
        ca = ""
        if check.ca:
            ca = f"/tmp/ca-{index}.crt"
            base64.b64decode(check.ca, validate=True)
            self.probes.sh(place, ["sh", "-c", 'echo "$1" | base64 -d > "$2"', "sh", check.ca, ca], 30)
        if check.grpc:
            self.probes.sh(place, ["sh", "-c", r"printf '\0\0\0\0\0' > /tmp/empty-message"], 30)
        result = self.probes.sh(place, curl_args(check, ca), timeout)
        return judge(check, result.stdout or result.stderr)

    def settle(self, item: tuple[int, Check]) -> tuple[bool, str, Check]:
        """Try until the check passes or the settling time is over."""
        index, check = item
        while True:
            answer = self.attempt(check, index)
            if answer[0] or time.monotonic() >= self.deadline or Probes.place(check) in self.probes.problems:
                return answer
            time.sleep(1.5)


def check_lab(chapter_id: str) -> int:
    lab = load(chapter_id)
    if not lab.checks:
        raise Stop(f"Chapter {lab.id} ({lab.chapter.title}) has no lab to check.")
    need("docker", "kind", "kubectl")
    if lab.cluster not in kind_clusters():
        raise Stop(f"There is no kind cluster {lab.cluster}, so there is nothing to check. "
                   f"To begin: make lab-start CH={lab.id}")
    context, _ = current_context()
    print(f"Chapter {lab.id}, {lab.chapter.title}: {len(lab.checks)} points, in kind-{lab.cluster}")
    if context != f"kind-{lab.cluster}":
        print(f"Note: kubectl points at {context or 'no context'}, so commands you type go there. "
              f"To switch: kubectl config use-context kind-{lab.cluster}")
    failed = 0
    with only(lab.cluster) as env:
        probes = Probes(env)
        try:
            probes.open([Probes.place(c) for c in lab.checks if c.options.get("from", "outside") != "outside"])
            checker = Checker(lab, env, probes)
            with ThreadPoolExecutor(max_workers=8) as pool:
                for index, (passed, found, check) in enumerate(pool.map(checker.settle, enumerate(lab.checks)), 1):
                    print(f"{'passed ' if passed else 'not yet'}  {index}. {check.name}", flush=True)
                    if passed:
                        continue
                    failed += 1
                    print(f"            expected: {expectation(check)}\n            found:    {found}\n"
                          f"            look at:  \"{lab.chapter.step_text(check.step)}\"\n"
                          f"            hint:     {' '.join(check.hint.split())}", flush=True)
        finally:
            probes.close()
    print(f"\n{len(lab.checks) - failed} of {len(lab.checks)} passed."
          + (f" The steps are in full-guide/{lab.options['chapter']}" if failed else " The lab is done."))
    return 1 if failed else 0


# --- lab-list. ---------------------------------------------------------------


def list_labs() -> int:
    print("Chapters with make lab-start CH=.. and make lab-check CH=..\n")
    print(f"{'CH':<7}{'points':<8}{'cluster':<19}{'lab-start takes about':<24}chapter")
    for lab in map(load, lab_ids()):
        measured = re.split(r" on ", lab.options.get("measured", "not measured"))[0]
        print(f"{lab.id:<7}{len(lab.checks):<8}{lab.cluster:<19}{measured:<24}{lab.chapter.title}")
    print("\nOther chapters have no lab files yet: follow their text. full-guide/examples/labs/README.md explains both.")
    return 0


def main(argv: list[str]) -> int:
    commands = {"start": start, "check": check_lab}
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(line_buffering=True)  # so that a refusal comes after the lines before it
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))  # so that `finally` removes the probe Pods
    try:
        if argv == ["list"]:
            return list_labs()
        if len(argv) == 2 and argv[0] in commands:
            return commands[argv[0]](argv[1])
        raise Stop("Usage: lab.py list | start CHAPTER | check CHAPTER, for example: lab.py start 02.03")
    except Stop as exc:
        print(exc, file=sys.stderr)
        return 2
    except BrokenPipeError:  # the reader of a pipe, such as `head`, has seen enough
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        return 141
    except KeyboardInterrupt:
        print("\nInterrupted.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
