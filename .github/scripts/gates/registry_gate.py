#!/usr/bin/env python3
"""G5, the registry half: every exception is registered, and every entry is alive.

Design section 5.4 keeps all exceptions in two files. This gate checks each in
both directions, and exits 1 if anything is out of step.

Namespaces above `restricted` (`security/namespace-exceptions.yaml`):
  * every entry has a namespace, a level (baseline or privileged), a reason,
    an upstream citation, a chapter that exists, and an `expires` date that is
    still ahead and no more than 12 months out;
  * every `pod-security.kubernetes.io/{enforce,audit,warn}` label set to
    baseline or privileged, in a chapter or an example tree, belongs to a
    registered namespace at that level;
  * every registered namespace is still labelled that way somewhere.

Scanner findings (`.trivyignore.yaml`, see scanner_registry.py):
  * every entry has an id, paths, a statement and a sound `expired_at`;
  * every entry still matches a finding. Trivy is run without the ignore file
    and the entry's id must appear at one of its paths. Misconfigurations are
    read the way the static gate reads them (chapter blocks, example files,
    rendered charts and overlays) and then from `trivy fs`; the other sections
    come from `trivy fs`;
  * a `GO-` entry under `vulnerabilities` is govulncheck's. Its paths must be
    Go module directories that job scans, and the job, not Trivy, proves that
    its finding is still there (ci_run.py);
  * no Trivy ignore file other than the registry exists, so no finding is
    suppressed outside it. (An inline `trivy:ignore` comment in a manifest the
    static gate reads is a failure there.)

Labels are found by reading, not by pattern alone: Namespace manifests (also
inside other objects, such as a Crossplane Composition), `kubectl label`
commands (each namespace one names), Terraform namespace labels, and charts
and overlays rendered the way the static gate renders them. Capsule's
`{managed: LEVEL}` is read as LEVEL. A label above restricted that none of
these can attach to a namespace is reported, never ignored. The gate also
aborts (exit 2) if it finds no `restricted` label anywhere, because the
guide's own namespaces are restricted and a reader that sees none has
stopped reading.

A level must be a literal: "level is not a literal" is reported for
  * a label whose value is not exactly restricted, baseline or privileged
    (`$2`, `${LEVEL}`, `{{ .level }}`, `var.level`, `<OLD-LEVEL>`), also in
    an escaped JSON string;
  * a label key built from a variable (`pod-security.kubernetes.io/$mode`,
    `$PSA/enforce`), or a whole key or its prefix passed through one (a jq
    `--arg k KEY`, `K=KEY`, `PSA=pod-security.kubernetes.io`), or written in
    a form the gate does not read (a JSON Pointer `KEY~1enforce`, a quote
    inside the key);
  * a Namespace, a `kubectl label` or a Terraform namespace whose name is not
    a literal (`$1`, `$NS`, `var.name`) and whose label is above restricted.
This is read in chapter fences (not captured output), shell scripts, YAML and
Terraform files, and the heredocs inside them. Rendered charts and the
manifests of Kustomize directories are exempt, because the gate reads what
they render, and so are evidence transcripts (the script that printed them
is read) and Rego, which only evaluates labels. Outside a Kustomize
directory, a level or a name the readers find that is not a literal, and
that no site accounts for, is reported even in an exempt file.

Each site must become a literal manifest, or be annotated where it is used.
An annotation is a comment line of its own:

    # registry: NAMESPACE LEVEL
    # registry: NAMESPACE LEVEL dry-run

NAMESPACE is a literal name. LEVEL is the most permissive level the call
gives it: restricted, baseline, privileged, or none for a request that sets
no level. `dry-run` marks a request sent with `--dry-run`, which creates
nothing. A comment whose second word is not a level is prose. Annotations
sit in the block of comment lines directly above:
  * a site that is not in a shell function: above its line, the heredoc that
    holds it, or a `for` loop around it;
  * for a site in a shell function (a helper): each call of the helper from
    outside the helpers, above the call's line, the heredoc it runs in (such
    as `run <<'CMD'`, whose body is printed) or a loop around it. A function
    that calls a helper is a helper too, so its calls are the ones annotated.
    A helper is called as a command, through a variable set to its name, as
    an argument of a command not known to leave its arguments alone
    (`timeout`, `sudo`, a wrapper from another file), or after the `}` that
    ends a definition on the same line.
The gate reads a call by putting its arguments in for `$1` to `$9`, `${N}`,
`${N:-word}`, `$@` and `$*` in each helper it reaches (`shift` and `set --`
move them), with the variables the helpers set on the way (`local
ns="$1"`; a plain assignment may not run, so the value from before stays
one it can have), and then reads every label it ends at as written there:
a Namespace document, a `kubectl label` command, or a command in a heredoc.
A call needs one annotation for each namespace those labels set, and no
more: a namespace labelled twice (enforce and warn) needs one, and a label
whose namespace the gate cannot name counts each time it runs. A label by
selector (`-l`, `--all`) names no namespace, so it cannot be annotated. A
`for` loop counts when what it runs uses its variable, or one set inside
it; a fixed call in a retry loop counts once. A loop the gate cannot count
(`while`, a list with `$(...)` or a glob) around a label that depends on it
is reported.

The gate checks each annotation against those labels:
  * the namespace must be the one a label names: the `name` of its
    Namespace, a namespace after `ns` in its `kubectl label` (or in an
    earlier stage of a pipeline it reads with `-f -`), the name of a
    Terraform namespace, or else a word of its command; or a quoted word of
    a loop around the call that names it and its level. A variable names a
    namespace only if this text sets it to that one value, or if it is the
    variable of a loop around the call. A variable set by `read`, `+=`,
    `printf -v`, `mapfile` or a `local` without a value names nothing;
  * the level must be the most permissive one those labels send, defaults
    (`${2:-privileged}`), variables set in this text and levels in a jq
    program included. If part of it is a value the gate cannot read (a
    parameter nothing passes, a variable from outside the text, `var.level`,
    a jq `env.LV`), the annotation's level is taken, if it is a level at
    least as permissive as those the gate can read: never none. A variable
    the gate cannot read still gives the levels written in what it is set
    to (`L="${L:-privileged}"`), as the least it can be;
  * `dry-run` must be there exactly when the request is a dry run: a kubectl
    write on the way (the call, the helper lines that pass it on, the label
    and its heredoc) carries `--dry-run` (client or server) and prints no
    manifest that a later command could apply (`-o name` prints none), and
    nothing on the way sends.
    A command the gate does not know (`$K`, a tool from another file) counts
    as one that sends.
An annotation that fits nothing is reported. A fitting annotation counts as
a label of that namespace in that file, except `none` and `dry-run`.

Exit codes: 0 in step. 1 a problem was found. 2 the gate could not trust itself:
a registry file is unreadable, the root is missing, the label reader is blind,
or a tool it needs (trivy, helm, kubectl) is missing or fails.

Usage:
    registry_gate.py [--root full-guide] [--also PATH ...] [--scan PATH ...]
                     [--namespace-registry FILE] [--scanner-registry FILE]
                     [--report OUT.json] [--today YYYY-MM-DD]
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path

import extract_blocks as eb
import gate_render as gr
import scanner_registry as sr
import static_gate as sg

ControlError = sg.ControlError

DEFAULT_NAMESPACE_REGISTRY = Path("security/namespace-exceptions.yaml")
LABEL_KEY = "pod-security.kubernetes.io"
MODES = ("enforce", "audit", "warn")
ABOVE_RESTRICTED = ("baseline", "privileged")
LEVELS = {"restricted": 0, "baseline": 1, "privileged": 2}
SKIP_DIRS = frozenset({".git", "node_modules", ".terraform"})
PRUNE_DIRS = frozenset({".claude", "site"})  # worktree copies and the built site
MAX_FILE_BYTES = 2_000_000
IGNORE_FILE_NAMES = (".trivyignore", ".trivyignore.yml", ".trivyignore.yaml")
SEVERITIES = "LOW,MEDIUM,HIGH,CRITICAL"
SCANNER_OF = {
    "misconfigurations": "misconfig",
    "vulnerabilities": "vuln",
    "secrets": "secret",
    "licenses": "license",
}
TRIVY_SKIP = ("**/.terraform", "**/node_modules", "**/.git", ".claude", "site")

_NAMESPACE_NAME = re.compile(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?")
_HIT = re.compile(
    rf"{re.escape(LABEL_KEY)}/(?P<mode>enforce|audit|warn)[\"'\]]*\s*[:=]+\s*"
    r"(?:\{\s*managed\s*:\s*)?[\"']?(?P<level>baseline|privileged)\b"
)
_TF_LABEL = re.compile(
    rf"[\"']{re.escape(LABEL_KEY)}/(?P<mode>enforce|audit|warn)[\"']\s*=\s*[\"'](?P<level>\w+)[\"']"
)
# A quoted name, or an expression such as var.name or lower("A"), so that a
# label under a name the gate cannot read is not credited to the namespace
# above it.
_TF_NAME = re.compile(r"\bname\s*=\s*(?:\"(?P<name>[^\"]+)\"|(?P<expr>[A-Za-z_][^\s#]*))")
_KUBECTL_LABEL = re.compile(r"\bkubectl\b.*?\blabel\b(?P<rest>.*)")
_NS_RESOURCES = ("ns", "namespace", "namespaces")
_PLAIN_LABEL = re.compile(rf"^{re.escape(LABEL_KEY)}/(?P<mode>enforce|audit|warn)=(?P<level>[\w-]+)$")


@dataclass(frozen=True)
class LabelUse:
    namespace: str
    mode: str  # enforce, audit or warn
    level: str  # restricted, baseline or privileged
    where: str
    # A second or later namespace of one `kubectl label`: the label word is
    # attached already, so it does not count again against the literal hits.
    also: bool = field(default=False, compare=False, repr=False)


@dataclass
class TreeScan:
    uses: list[LabelUse]
    unattached: list[str]  # messages for labels no reader could attach to a namespace
    nonliteral: list[str] = field(default_factory=list)  # labels whose key, level or name is not a literal


@dataclass(frozen=True)
class NamespaceEntry:
    namespace: str
    level: str
    problems: tuple[str, ...] = ()
    chapter: str = ""  # relative to the guide root, as written in the entry


@dataclass
class NamespaceRegistry:
    entries: list[NamespaceEntry] = field(default_factory=list)
    problems: list[str] = field(default_factory=list)
    path: Path = DEFAULT_NAMESPACE_REGISTRY


# --- reading labels ----------------------------------------------------------


def labels_in_documents(docs, where: str) -> list[LabelUse]:
    """Return the Pod Security labels of every Namespace in parsed YAML documents.

    A Namespace nested inside another object (a Crossplane Composition, a
    ManifestWork) counts. `-version` labels are not levels and are skipped.
    """
    uses: list[LabelUse] = []

    def walk(node) -> None:
        if isinstance(node, dict):
            meta = node.get("metadata")
            if node.get("kind") == "Namespace" and isinstance(meta, dict):
                name, labels = meta.get("name"), meta.get("labels")
                if isinstance(name, str) and isinstance(labels, dict):
                    for mode in MODES:
                        level = labels.get(f"{LABEL_KEY}/{mode}")
                        if isinstance(level, str) and level.strip():
                            uses.append(LabelUse(name, mode, level.strip(), where))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for item in node:
                walk(item)

    walk(docs)
    return uses


def _tokens(line: str) -> list[str]:
    import shlex

    try:
        return shlex.split(line, comments=False, posix=True)
    except ValueError:
        return line.split()


def labels_in_shell(text: str, where: str) -> list[LabelUse]:
    """Return the labels `kubectl label` commands in text put on a namespace.

    Each command on a line is read apart (`a && b`, `f() { ...; }`), and
    every namespace a command names gets its labels: `ns a b`, `ns/a ns/b`,
    with flags, their values and redirections between them. A command that
    names no namespace the gate can read (a selector, `--all`, `-f FILE`, a
    resource that is not a namespace) credits none, so its label is
    reported as one that cannot be attached.
    """
    uses: list[LabelUse] = []
    # `\\` before a newline is a continuation too, in an unquoted heredoc
    for line in re.sub(r"\\\\?\n", " ", text).splitlines():
        stripped = line.strip().removeprefix("$").strip()
        if stripped.startswith("#"):
            continue
        for command in _shell_parts(stripped)[0]:
            found = _KUBECTL_LABEL.search(command)
            if not found:
                continue
            targets = _label_targets(command) or []
            for word in _tokens(found.group("rest")):
                label = _PLAIN_LABEL.match(word)
                if not label:
                    continue
                for k, namespace in enumerate(targets):
                    uses.append(LabelUse(namespace, label.group("mode"), label.group("level"), where, also=k > 0))
    return uses


def labels_in_terraform(text: str, where: str) -> list[LabelUse]:
    """Return the Pod Security labels in Terraform text, each under the nearest `name =` above it."""
    return [LabelUse(name, mode, level, where) for _, name, mode, level in _terraform_labels(text.splitlines())]


def _terraform_labels(lines: list[str]):
    """Yield (index, name, mode, level) for each Terraform label, under the nearest `name =` above it.

    A name written as an expression (`var.name`) is yielded as written, so
    the caller sees that it is not a literal.
    """
    name = None
    for index, line in enumerate(lines):
        found = _TF_NAME.search(line)
        if found and not line.lstrip().startswith(("#", "//")):
            name = found.group("name") or found.group("expr")
        label = _TF_LABEL.search(line)
        if label and name:
            yield index, name, label.group("mode"), label.group("level")


def hits_above_restricted(text: str) -> Counter:
    """Count every literal label set to baseline or privileged, ignoring comment lines."""
    hits: Counter = Counter()
    for line in text.splitlines():
        if line.lstrip().startswith(("#", "//")):
            continue
        for found in _HIT.finditer(line):
            hits[(found.group("mode"), found.group("level"))] += 1
    return hits


# --- levels that are not literals --------------------------------------------

ANNOTATION_LEVELS = ("restricted", "baseline", "privileged", "none")
DRY_RUN = "dry-run"
NOT_LITERAL = "level is not a literal"
_MODE_KEY = re.compile(rf"{re.escape(LABEL_KEY)}/(?P<mode>enforce|audit|warn)(?![\w-])")
# The key with a variable, a template, a placeholder or a quote after the
# slash (`KEY/$mode`, `KEY/"$mode"`, `KEY/' + mode`).
_BUILT_KEY = re.compile(rf"{re.escape(LABEL_KEY)}/(?:[$({{<%`\\\"'])")
# A key written as a JSON Pointer (`KEY~1enforce`, in a JSON Patch), or a word
# after the slash that is not a mode (`KEY/en"force"`).
_POINTER_KEY = re.compile(rf"{re.escape(LABEL_KEY)}~1")
_ODD_KEY = re.compile(rf"{re.escape(LABEL_KEY)}/(?!(?:enforce|audit|warn)(?:-version)?(?![\w-])|(?:enforce|audit|warn)-(?!\w))\w")
# A mode joined onto a variable that holds the prefix: `$PSA/enforce=...`.
_VAR_KEY = re.compile(r"\$\{?[A-Za-z_]\w*\}?[\"']?/(?:enforce|audit|warn)[\"']?\s*[:=](?!=)")
# A whole mode key, or the prefix alone, handed to a variable: a jq `--arg`,
# or an assignment.
_HELD_KEY = re.compile(
    r"(?:--arg(?:json)?\s+\w+\s+|(?:^|[\s;&|(])(?:(?:export|local|readonly|declare|typeset)(?:\s+-\w+)*\s+)?"
    r"[A-Za-z_]\w*\s*:?=\s*)"
    rf"[\"']{{0,2}}{re.escape(LABEL_KEY)}(?:/(?:enforce|audit|warn))?/?(?![\w.-])[\"']{{0,2}}(?=[\s;,)]|$)"
)
_LITERAL_VALUE = re.compile(r"[\"']?(?:restricted|baseline|privileged)[\"']?(?![\w-])")
_MANAGED_VALUE = re.compile(r"\{\s*managed\s*:\s*[\"']?(?:restricted|baseline|privileged)[\"']?\s*\}")
_LEVEL_WORD = re.compile(r"(?<![\w.-])(restricted|baseline|privileged)(?![\w-]|\.\w)")
_ANNOTATION = re.compile(r"^\s*(?:#|//)\s*registry:(?P<body>.*)$")
_ANNOTATION_ANYWHERE = re.compile(r"^[ \t]*(?:#|//)[ \t]*registry:", re.MULTILINE)
_HEREDOC_START = eb._HEREDOC  # a `<<<` here-string starts none
_FUNCTION = re.compile(
    r"^(?P<indent>[ \t]*)(?:function[ \t]+(?P<kw>[A-Za-z_][\w:.-]*)[ \t]*(?:\(\))?|(?P<name>[A-Za-z_][\w:.-]*)[ \t]*\(\))"
    r"[ \t]*\{(?P<rest>.*)$"
)
_ANY_ASSIGNMENT = re.compile(
    r"(?:^|[\s;(])(?:(?:export|readonly|local|declare|typeset)(?:\s+-\w+)*\s+)?(?P<var>[A-Za-z_]\w*)(?P<plus>\+?)="
)
_ASSIGNMENT = re.compile(
    _ANY_ASSIGNMENT.pattern + r"(?:\"(?P<dq>[^\"$`\s]*)\"|'(?P<sq>[^'\s]*)'|(?P<bare>[^\s;\"'$`()]+))"
)
_VARIABLE = re.compile(r"\$\{?(?P<var>[A-Za-z_]\w*)\}?")
# A value the shell fills in: a variable, a positional or special parameter, a
# command substitution or a backtick.
_REFERENCE = re.compile(r"\$(?:\{?(?P<var>[A-Za-z_]\w*)|\{?[0-9@*#?!$-]|\()|`")
_WORD_ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*=")
_REDIRECT = re.compile(r"^(?:\d+|&)?(?:>>?\|?|<<?|<>|>&|<&)(?P<target>.*)$")
_SHELL_WORDS = frozenset({"if", "then", "else", "elif", "fi", "do", "done", "while", "until", "!", "time", "{", "}", "esac"})
# Commands that never run an argument as a command. A helper's name as an
# argument of any other command (sudo, timeout, a wrapper sourced from
# elsewhere) is read as a call of the helper.
_INERT = frozenset({
    "kubectl", "oc", "helm", "kind", "docker", "git", "curl", "wget", "echo", "printf", "cat", "grep", "egrep",
    "fgrep", "sed", "awk", "jq", "yq", "cut", "tr", "sort", "uniq", "head", "tail", "wc", "tee", "diff", "base64",
    "ls", "cp", "mv", "rm", "mkdir", "touch", "cd", "sleep", "test", "[", "[[", "type", "declare", "typeset",
    "local", "export", "readonly", "unset", "read", "return", "exit", "shift", "set",
})  # fmt: skip
_WRITE_VERBS = frozenset({"apply", "create", "replace", "label", "annotate", "patch", "edit", "set"})
_KUBECTL_VALUE_FLAGS = frozenset({
    "-n", "--namespace", "--context", "--kubeconfig", "--cluster", "--user", "--as", "--as-group", "-s", "--server",
    "--token", "--request-timeout",
})  # fmt: skip
# A dry run that sends nothing. `--dry-run=none` sends the request.
_DRY_FLAG = re.compile(r"^--dry-run(?:=(?:client|server|true))?$")
_READS_STDIN = re.compile(r"(?:^|\s)(?:-f|--filename)(?:\s+|=)-(?=\s|$)")
_OUTPUT_FLAG = re.compile(r"^(?:-o|--output)(?:=.*)?$|^-o\S+$")


@dataclass(frozen=True)
class Site:
    """A Pod Security label the gate cannot read as a literal."""

    line: int  # 0-based, in the text it was found in
    kind: str  # "level", "key" or "name"
    value: str  # the level or the namespace as written; "" for a key
    reason: str


@dataclass(frozen=True)
class Annotation:
    line: int
    namespace: str
    level: str  # restricted, baseline, privileged or none
    dry_run: bool


def _is_comment(line: str) -> bool:
    return line.lstrip().startswith(("#", "//"))


def literal_name(name: str) -> bool:
    return bool(_NAMESPACE_NAME.fullmatch(name)) and len(name) <= 63


def _bare(value: str) -> str:
    found = re.match(r"[\"']?([^\"'\s,;]*)", value.strip())
    return found.group(1) if found else ""


def label_settings(line: str):
    """Yield (mode, value) for each place the line sets a Pod Security mode.

    A key followed by `:` or `=` sets it (YAML, JSON, HCL, `kubectl label`),
    and so does a subscript assignment, `labels["KEY"] = value` (Go, jq). A
    subscript followed by anything else reads it (CEL, jsonpath), and a key
    with no `:` or `=` after it (`-L KEY`) only names it. Quotes escaped
    inside a string (`\\"KEY\\":\\"$L\\"`) are read as quotes.
    """
    line = line.replace('\\"', '"').replace("\\'", "'")
    for found in _MODE_KEY.finditer(line):
        before, after = line[: found.start()], line[found.end() :]
        if after[:1] in ("'", '"'):
            after = after[1:]
        opener = before[:-1] if before[-1:] in ("'", '"') else before
        if opener.rstrip().endswith("["):
            close = re.match(r"\s*\]\s*\)?\s*(?:\|=|=(?!=))", after)
        else:
            close = re.match(r"\s*(?::(?![:=])|=(?!=))", after)
        if close:
            yield found.group("mode"), after[close.end() :].strip()


def line_sites(line: str, index: int) -> list[Site]:
    """Return the site on one line where a key or a level is not a literal, if any."""
    if _is_comment(line):
        return []
    if _VAR_KEY.search(line):
        return [Site(index, "key", "", "the label key is built from a variable")]
    if LABEL_KEY not in line:
        return []
    if _BUILT_KEY.search(line):
        return [Site(index, "key", "", "the label key is built from a variable")]
    if _POINTER_KEY.search(line) or _ODD_KEY.search(line):
        return [Site(index, "key", "", "the label key is not written as one the gate reads")]
    if _HELD_KEY.search(line):
        return [Site(index, "key", "", "the label key is passed through a variable, so the level it gets cannot be read")]
    for mode, value in label_settings(line):
        if not (_LITERAL_VALUE.match(value) or _MANAGED_VALUE.match(value)):
            shown = _bare(value) or value[:30] or "nothing"
            return [Site(index, "level", _bare(value), f"the {mode} level is `{shown}`, not restricted, baseline or privileged")]
    return []


def _name_site(index: int, name: str) -> Site:
    return Site(index, "name", name, f"the namespace name `{name}` is not a literal")


def _logical_lines(lines: list[str]):
    """Yield (index, text): each line, with the lines a trailing backslash continues joined on."""
    i = 0
    while i < len(lines):
        start, parts = i, [lines[i]]
        while parts[-1].endswith("\\") and i + 1 < len(lines):
            parts[-1] = parts[-1][:-1]
            i += 1
            parts.append(lines[i])
        yield start, " ".join(parts)
        i += 1


def _shell_name_sites(lines: list[str]) -> list[Site]:
    """`kubectl label` commands that put a level above restricted on a namespace named by a variable."""
    sites = []
    for index, text in _logical_lines(lines):
        for use in labels_in_shell(text + "\n", ""):
            if use.level in ABOVE_RESTRICTED and not literal_name(use.namespace):
                sites.append(_name_site(index, use.namespace))
    return sites


def _yaml_name_sites(lines: list[str], start: int, end: int) -> list[Site]:
    """Namespaces in lines[start:end] that are labelled above restricted but named by a variable."""
    piece = lines[start:end]
    sites = []
    for use in labels_in_documents(eb.load_documents("\n".join(piece) + "\n") or [], ""):
        if use.level not in ABOVE_RESTRICTED or literal_name(use.namespace):
            continue
        named = re.compile(rf"^\s*name\s*:\s*[\"']?{re.escape(use.namespace)}[\"']?\s*$")
        at = next((start + k for k, line in enumerate(piece) if named.match(line)), start)
        sites.append(_name_site(at, use.namespace))
    return sites


def _terraform_name_sites(lines: list[str]) -> list[Site]:
    return [
        _name_site(index, name)
        for index, name, _, level in _terraform_labels(lines)
        if level in ABOVE_RESTRICTED and not literal_name(name)
    ]


def _shell_parts(line: str, pipes: bool = True) -> tuple[list[str], str]:
    """Split the code of a shell line into commands; return them and the code without its comment.

    Quotes are respected. `;`, `&&`, `||`, `&`, `(`, `)`, `$(` and a backtick
    outside quotes end a command, and so does `|`, unless pipes is False:
    then each part is a whole pipeline. `>&` and `<&` are redirections.
    """
    parts, current, quote, i = [], [], "", 0
    while i < len(line):
        char = line[i]
        if quote:
            current.append(char)
            if char == "\\" and quote == '"' and i + 1 < len(line):
                current.append(line[i + 1])
                i += 1
            elif char == quote:
                quote = ""
        elif char in ("'", '"'):
            quote = char
            current.append(char)
        elif char == "\\" and i + 1 < len(line):
            current.append(line[i : i + 2])
            i += 1
        elif char == "#" and (i == 0 or line[i - 1] in " \t;"):
            break
        elif char == "|" and not pipes and not line.startswith("||", i) and line[i - 1 : i] != "|":
            current.append(char)
        elif char == "&" and line[i - 1 : i] in ("<", ">"):
            current.append(char)
        elif char in ";|&()`" or line.startswith("$(", i):
            parts.append("".join(current))
            current = []
            if line.startswith("$(", i):
                i += 1
        else:
            current.append(char)
        i += 1
    parts.append("".join(current))
    code = line[:i] if i < len(line) else line
    return [p for p in parts if p.strip()], code


def _heredoc_spans(lines: list[str]) -> list[tuple[int, int, int]]:
    """Return (opener, first body line, end) for every heredoc; the body is lines[first:end]."""
    spans, i = [], 0
    while i < len(lines):
        opener, line = i, lines[i]
        i += 1
        if _is_comment(line):
            continue
        for found in _HEREDOC_START.finditer(_shell_parts(line)[1]):
            delimiter = found.group("bare") or found.group("sq") or found.group("dq")
            first = i
            while i < len(lines):
                current = lines[i].lstrip("\t") if found.group("dash") == "-" else lines[i]
                if current.strip() == delimiter:
                    break
                i += 1
            spans.append((opener, first, i))
            i += 1
    return spans


def _loop_list(text: str) -> tuple[str, list[str] | None] | None:
    """Return the variable and the words of a `for NAME in WORDS` loop; the words are None if not literal.

    A command substitution, a glob, brace expansion or an unquoted variable
    (which splits into words) makes the list unknown.
    """
    found = re.search(r"\bfor\s+(?P<var>[A-Za-z_]\w*)\s+in\s+(?P<list>.*?)\s*(?:;\s*do\b.*)?$", _shell_parts(text)[1])
    if not found:
        return None
    words, quote = found.group("list"), ""
    for i, char in enumerate(words):
        if quote:
            quote = "" if char == quote else quote
            if quote == '"' and words.startswith(("$(", "`"), i):
                return found.group("var"), None
        elif char in ("'", '"'):
            quote = char
        elif char in "$`*?{[":
            return found.group("var"), None
    return found.group("var"), _tokens(words)


def loop_iterations(line: str) -> int | None:
    """Return how many times a `for NAME in WORDS` loop runs, or None if the gate cannot count it (also `while`)."""
    found = _loop_list(line)
    return len(found[1]) if found and found[1] is not None else None


_BREAK = ("", " ", "\t", ";", "&", "|", "(", ")")
_DEFAULT = re.compile(r"\$\{[^}:]*:?[-=+](?P<word>[^}]*)\}")


def _written_levels(text: str) -> list[str]:
    """Return the levels written in text: as words, and as the defaults of parameters (`${L:-privileged}`)."""
    levels = list(_LEVEL_WORD.findall(text))
    for default in _DEFAULT.finditer(text):
        levels += re.findall(r"restricted|baseline|privileged", default.group("word"))
    return levels
_FOR_IN = re.compile(r"(?:^|[;&|(]|\bdo\b|\bthen\b|\belse\b)\s*for\s+[A-Za-z_]\w*\s+in\b")
_JQ_ENV = re.compile(r"\benv\.\w|\$ENV\b|\benv\[|\bgetenv\b")


def _word_at(text: str, i: int) -> str:
    """Return the shell word that starts at text[i], quotes and `$(...)` kept whole."""
    quote, depth, j = "", 0, i
    while j < len(text):
        char = text[j]
        if quote:
            if char == "\\" and quote == '"':
                j += 1
            elif char == quote:
                quote = ""
        elif char in ("'", '"'):
            quote = char
        elif char == "\\":
            j += 1
        elif text.startswith("$(", j):
            depth += 1
            j += 1
        elif char == "(" and depth:
            depth += 1
        elif char == ")" and depth:
            depth -= 1
        elif char in " \t;&|)" and not depth:
            break
        j += 1
    return text[i:j]


def _assignments(code: str):
    """Yield (variable, its literal value or None, the value as written) for each `NAME=value` in shell code."""
    for found in _ANY_ASSIGNMENT.finditer(code):
        raw = _word_at(code, found.end())
        literal = _ASSIGNMENT.match(code, found.start())
        end = literal.end() if literal else 0
        if literal and not found.group("plus") and (end == len(code) or code[end] in " \t;&|)"):
            yield found.group("var"), literal.group("dq") or literal.group("sq") or literal.group("bare") or "", raw
        else:
            yield found.group("var"), None, raw


_READ_VALUE_FLAGS_EARLY = frozenset({"-p", "-d", "-n", "-N", "-t", "-u", "-i"})


def _sets_without_equals(words: list[str]) -> list[str]:
    """Return the variables a command sets without `=`: read, printf -v, mapfile, a bare local or declare.

    `export NAME` and `readonly NAME` keep the value, so they set nothing.
    """
    while words and words[0] in ("while", "until", "if", "elif", "!", "do", "then", "else", "{"):
        words = words[1:]
    head, names = (words[0] if words else ""), []
    if head == "read":
        skip = False
        for word in words[1:]:
            if skip:
                skip = False
            elif word.startswith("-"):
                skip = word in _READ_VALUE_FLAGS_EARLY or word == "-a"
                if word == "-a":
                    names.append("")  # the array name follows
            else:
                names.append(word)
    elif head == "printf" and "-v" in words[:-1]:
        names.append(words[words.index("-v") + 1])
    elif head in ("mapfile", "readarray") and len(words) > 1:
        names.append(words[-1])
    elif head in ("local", "declare", "typeset"):
        names += [w for w in words[1:] if not w.startswith("-") and "=" not in w]
    return [name for name in names if re.fullmatch(r"[A-Za-z_]\w*", name)]


def _definition_end(code: str, depth: int) -> int | None:
    """Return the index of the `}` that closes a definition open `depth` deep at the start of code, if any."""
    quote, i = "", 0
    while i < len(code):
        char = code[i]
        if quote:
            if char == "\\" and quote == '"':
                i += 1
            elif char == quote:
                quote = ""
        elif char in ("'", '"'):
            quote = char
        elif char == "\\":
            i += 1
        elif char in "{}" and code[i - 1 : i] in _BREAK and code[i + 1 : i + 2] in _BREAK:
            depth += 1 if char == "{" else -1
            if depth == 0:
                return i
        i += 1
    return None


def _outside_single_quotes(text: str) -> str:
    """Return a shell text without its single-quoted parts, where the shell fills nothing in (a jq program)."""
    kept, quote = [], ""
    for i, char in enumerate(text):
        if quote == "'":
            quote = "" if char == "'" else quote
            continue
        if quote == '"':
            quote = "" if char == '"' and text[i - 1 : i] != "\\" else quote
        elif char == "'":
            quote = "'"
            continue
        elif char == '"':
            quote = '"'
        kept.append(char)
    return "".join(kept)


_POSITIONAL = re.compile(
    r"(?P<q>\"?)\$(?:(?P<n>[1-9])|\{(?P<b>[1-9])(?:(?P<op>:?[-=+?])(?P<word>[^}]*))?\}|(?P<all>[@*]))(?P=q)"
)


def _put_args(text: str, args: list[str]) -> str:
    """Put a call's arguments in for `$1` to `$9`, `${N}`, `${N:-word}`, `$@` and `$*` in a line of the function it calls.

    A default stands where the argument is missing or empty; where the
    argument is a variable, the default stays on it (`${LV:-word}`), since
    the variable may be empty.
    """

    def quoted(word: str) -> str:
        return '"' + word.replace("\\", "\\\\").replace('"', '\\"') + '"'

    def put(found: re.Match) -> str:
        if found.group("all"):
            return " ".join(quoted(a) for a in args)
        n = int(found.group("n") or found.group("b"))
        present = n <= len(args)
        value, op, word = (args[n - 1] if present else ""), found.group("op"), found.group("word") or ""
        if op and not op.endswith("?"):
            empty = not present or (op.startswith(":") and value == "")
            variable = _VARIABLE.fullmatch(value)
            if op.endswith("+"):
                value = "" if empty else word
            elif empty:
                value = word
            elif variable:
                return '"${' + variable.group("var") + op + word + '}"'
        return quoted(value)

    return _POSITIONAL.sub(put, text)


class ShellText:
    """The parts of a shell text the annotations hang on: heredocs, functions, loops and variables."""

    def __init__(self, lines: list[str], shell: bool = True):
        self.lines = lines
        self.heredocs = _heredoc_spans(lines) if shell else []
        self.opener_of = {j: opener for opener, first, end in self.heredocs for j in range(first, end)}
        self.functions: dict[str, list[tuple[int, int]]] = {}
        self.loops: list[tuple[int, int]] = []
        # loop line -> the variable and words of each loop that starts on it (words None if not countable)
        self.loop_words: dict[int, list[tuple[str, list[str] | None]]] = {}
        self.assigned: dict[str, set[str]] = {}  # literal values
        self.unreadable: set[str] = set()  # variables also set to something else: $(...), read, +=
        self.assigned_at: dict[int, set[str]] = {}  # line -> the variables it sets
        self.raw: dict[str, list[str]] = {}  # variable -> its values as written, readable or not
        self.logical_text = dict(_logical_lines(lines))
        self.logical_start: dict[int, int] = {}  # line -> the line its logical line starts on
        starts = sorted(self.logical_text)
        for k, start in enumerate(starts):
            for j in range(start, starts[k + 1] if k + 1 < len(starts) else len(lines)):
                self.logical_start[j] = start
        if shell:
            self._read()

    def code_lines(self):
        """Yield (index, line) for the lines that are shell code: not comments, not heredoc bodies."""
        for index, line in enumerate(self.lines):
            if index not in self.opener_of and not _is_comment(line):
                yield index, line

    def _read(self) -> None:
        code = dict(self.code_lines())
        for index, line in code.items():
            found = _FUNCTION.match(line)
            if found:
                name = found.group("kw") or found.group("name")
                last = index
                if _definition_end(_shell_parts(found.group("rest"))[1], 1) is None:
                    closing = re.compile(rf"^{re.escape(found.group('indent'))}\}}")
                    last = next((j for j in code if j > index and closing.match(code[j])), index)
                self.functions.setdefault(name, []).append((index, last))
        stack: list[int] = []
        pending = None
        for index, text in _logical_lines(self.lines):
            if index not in code:
                continue
            code_text = _shell_parts(text)[1]
            fors = iter(list(_FOR_IN.finditer(code_text)))
            for part in _shell_parts(text)[0]:
                words = _tokens(part)
                k = 0
                while k < len(words) and words[k] in ("do", "then", "else", "{", "!", "time"):
                    if words[k] == "do":
                        stack.append(index if pending is None else pending)
                        pending = None
                    k += 1
                head = words[k] if k < len(words) else ""
                if head in ("for", "while", "until", "select") and pending is None:
                    pending = index
                    listed = None
                    if head == "for" and words[k + 2 : k + 3] == ["in"]:
                        # the list may hold `$(...)`, which ends the part: read it from the line
                        hit = next(fors, None)
                        listed = _loop_list(code_text[hit.start() :].lstrip(";&|( \t")) if hit else None
                        listed = listed or ("", None)
                    self.loop_words.setdefault(index, []).append(listed or ("", None))
                elif head == "done" and stack:
                    self.loops.append((stack.pop(), index))
                for name in _sets_without_equals(words[k:]):
                    self.unreadable.add(name)
                    self.assigned_at.setdefault(index, set()).add(name)
            for var, value, raw in _assignments(code_text):
                self.assigned_at.setdefault(index, set()).add(var)
                self.raw.setdefault(var, []).append(raw)
                if value is None:
                    self.unreadable.add(var)
                else:
                    self.assigned.setdefault(var, set()).add(value)

    def function_at(self, index: int) -> str | None:
        """Return the innermost function whose definition holds the line."""
        best = None
        for name, spans in self.functions.items():
            for first, last in spans:
                if first <= index <= last and (best is None or first > best[1]):
                    best = (name, first)
        return best[0] if best else None

    def lines_of(self, name: str) -> list[int]:
        return [j for first, last in self.functions.get(name, []) for j in range(first, last + 1)]

    def inside_text(self, name: str, index: int) -> str:
        """Return the part of a line of a function that is inside its definition, continued lines joined.

        A line a backslash continues onto belongs to the line it continues,
        so it has no text of its own.
        """
        if self.logical_start.get(index, index) != index:
            return ""
        text = self.logical_text.get(index, self.lines[index])
        for first, last in self.functions.get(name, []):
            if first <= index <= last:
                if index == first:
                    found = _FUNCTION.match(text)
                    text = found.group("rest") if found else text
                if index == last:
                    code = _shell_parts(text)[1]
                    end = _definition_end(code, 1)
                    text = code[:end] if end is not None else text
        return text

    def after_definition(self, index: int) -> str:
        """Return the code after the `}` that ends a function definition on this line, if one ends here."""
        for spans in self.functions.values():
            for first, last in spans:
                if last == index:
                    text = self.lines[index]
                    found = _FUNCTION.match(text) if first == index else None
                    code = _shell_parts(found.group("rest") if found else text)[1]
                    end = _definition_end(code, 1)
                    return code[end + 1 :] if end is not None else ""
        return ""

    def values(self, var: str, loops=(), binds=None) -> set[str] | None:
        """Return the literal values `$var` can have, or None if the text does not say them all.

        The variable of a loop around the line has the loop's words; a
        variable a helper on the way sets (binds) has the values it sets
        there; any other variable has the values it is set to, unless one of
        them is not a literal or it is never set here.
        """
        for loop in loops:
            for name, words in self.loop_words.get(loop, []):
                if name == var:
                    return set(words) if words is not None else None
        if binds and var in binds:
            found = [value for value, _ in binds[var]]
            return None if None in found else set(found)
        if var in self.unreadable or var not in self.assigned:
            return None
        return self.assigned[var]

    def hints(self, var: str, binds=None, seen: frozenset = frozenset()) -> list[str]:
        """Return the levels written in what a variable is set to, also where the gate cannot read it all."""
        if var in seen:
            return []
        raws = [raw for _, raw in binds[var]] if binds and var in binds else self.raw.get(var, [])
        levels = []
        for raw in raws:
            levels += _written_levels(raw)
            for found in _REFERENCE.finditer(raw):
                if found.group("var"):
                    levels += self.hints(found.group("var"), binds, seen | {var})
        return levels

    def named_by(self, word: str, loops=(), binds=None) -> set[str]:
        """Return the namespaces a word names: itself, a loop's words, or the one value a variable is set to."""
        found = _VARIABLE.fullmatch(word)
        if not found:
            return {word}
        var = found.group("var")
        values = self.values(var, loops, binds) or set()
        if any(name == var for loop in loops for name, _ in self.loop_words.get(loop, [])):
            return values
        return values if len(values) == 1 else set()  # a name set twice could be either

    def _held(self, word: str, helpers: set[str]) -> set[str]:
        """Return the helpers a `$var` word runs, as a command or a runner's argument."""
        found = _VARIABLE.fullmatch(word)
        return (self.values(found.group("var")) or set()) & helpers if found else set()

    def helper_calls(self, text: str, helpers: set[str]):
        """Yield (helper, the words after it) for each call of a helper in a line of shell.

        A helper is called as a command (after any redirection or assignment),
        through a variable set to its name, or as an argument of a command
        that is not known to leave its arguments alone (`timeout 60 ns_ok`,
        `sudo ns`, a wrapper from another file). A quoted argument with
        spaces in it is read as a command too.
        """
        for part in _shell_parts(text)[0]:
            words = _tokens(part)
            i = 0
            while i < len(words):
                redirect = _REDIRECT.match(words[i])
                if words[i] in _SHELL_WORDS or _WORD_ASSIGNMENT.match(words[i]):
                    i += 1
                elif redirect:
                    i += 1 if redirect.group("target") else 2
                else:
                    break
            if i >= len(words) or words[i] in ("for", "select", "case", "in"):
                continue
            head, args = words[i], words[i + 1 :]
            held = self._held(head, helpers)
            if head in helpers:
                yield head, args
            elif held:
                for name in sorted(held):
                    yield name, args
            elif head.rsplit("/", 1)[-1] not in _INERT:
                for k, word in enumerate(args):
                    for name in sorted(({word} & helpers) | self._held(word, helpers)):
                        yield name, args[k + 1 :]
            for word in args:
                if re.search(r"\s", word):
                    yield from self.helper_calls(word, helpers)

    def calls(self, text: str, helpers: set[str]) -> Counter:
        """Count the calls of each helper in a line of shell."""
        return Counter(name for name, _ in self.helper_calls(text, helpers))

    def loops_around(self, index: int) -> list[int]:
        return [first for first, last in self.loops if first <= index <= last]

    def names(self, text: str, namespace: str, loops=(), binds=None) -> bool:
        """True if text names the namespace: as a word, or through a variable that names it."""
        if re.search(rf"(?<![\w-]){re.escape(namespace)}(?![\w-])", text):
            return True
        return any(namespace in self.named_by(found.group(0), loops, binds) for found in _VARIABLE.finditer(text))


def parse_annotations(lines: list[str], where_line) -> tuple[list[Annotation], list[str]]:
    """Read every `# registry: NAMESPACE LEVEL [dry-run]` comment; report the malformed ones.

    A comment is an annotation when its second word is a level; any other
    comment that starts with `registry:` is prose. A misspelt annotation
    therefore covers nothing, and the label it was meant for is reported.
    """
    found, problems = [], []
    for index, line in enumerate(lines):
        match = _ANNOTATION.match(line)
        if not match:
            continue
        words = match.group("body").split()
        if len(words) < 2 or words[1] not in ANNOTATION_LEVELS:
            continue  # an ordinary comment that starts with "registry:"
        namespace, level, flags = words[0], words[1], words[2:]
        if not literal_name(namespace) or flags not in ([], [DRY_RUN]):
            problems.append(
                f"{where_line(index)}: a registry annotation must read `# registry: NAMESPACE LEVEL` or "
                f"`# registry: NAMESPACE LEVEL dry-run`, with a literal namespace and a level of "
                f"{', '.join(ANNOTATION_LEVELS)}; this one reads `{line.strip()}`"
            )
            continue
        found.append(Annotation(index, namespace, level, bool(flags)))
    return found, problems


def _comment_block_above(lines: list[str], index: int) -> range:
    first = index
    while first > 0 and _is_comment(lines[first - 1]):
        first -= 1
    return range(first, index)


def _most_permissive(levels) -> str | None:
    levels = list(levels)
    return max(levels, key=LEVELS.__getitem__) if levels else None


def _reach(shell: ShellText, start: set[str], helpers: set[str]) -> set[str]:
    """Return the helpers that the helpers in start call, directly or not, start included."""
    seen, todo = set(), list(start & helpers)
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        for j in shell.lines_of(name):
            todo += list(shell.calls(shell.inside_text(name, j), helpers - seen))
    return seen


_KUBECTL_NS_VERB = re.compile(r"\b(?:kubectl|oc)\b.*?\b(?:label|annotate|patch)\b(?P<rest>.*)")
_KUBECTL_FLAG_VALUES = _KUBECTL_VALUE_FLAGS | {
    "-o", "--output", "-l", "--selector", "-f", "--filename", "--field-manager", "--resource-version", "--template",
    "-p", "--patch", "--patch-file", "--type", "--field-selector", "-k", "--kustomize",
}  # fmt: skip


def _label_targets(command: str) -> list[str] | None:
    """Return the namespaces a `kubectl label`, `annotate` or `patch` names: the words after `ns`, and `ns/NAME`.

    Flags and their values, redirections, and the labels themselves
    (`KEY=VALUE`, `KEY-`) are not namespaces, so a label by selector (`-l`,
    `--all`) names none. None if the command is not one of these, or if it
    takes its object from a file or a pipe (`-f -`), where it is named.
    """
    found = _KUBECTL_NS_VERB.search(command)
    if not found:
        return None
    if re.search(r"(?:^|\s)(?:-f|--filename|-k|--kustomize)(?:[\s=]|$)", found.group("rest")):
        return None
    targets, after, skip = [], False, False
    for word in _tokens(found.group("rest")):
        placeholder = re.fullmatch(r"<[A-Za-z][\w.-]*>", word)  # `<NS>` in a chapter: a name, not a redirection
        redirect = None if placeholder else _REDIRECT.match(word)
        if not word.strip():
            continue
        if skip:
            skip = False
        elif redirect:
            skip = not redirect.group("target")
        elif word.startswith("-"):
            skip = "=" not in word and word in _KUBECTL_FLAG_VALUES
        elif word.lower().startswith(("ns/", "namespace/", "namespaces/")):
            targets.append(word.split("/", 1)[1])
        elif word.lower() in _NS_RESOURCES and not after:
            after = True
        elif after and "=" not in word and not word.endswith("-"):
            targets.append(word)
    return targets


@dataclass(frozen=True)
class _Unit:
    """One label as written: a command, or a YAML document in a heredoc or a file, or a Terraform block."""

    sites: tuple[Site, ...]
    lines: tuple[int, ...]
    opener: int | None  # the heredoc that holds it
    kind: str  # "command", "yaml" or "terraform"
    function: str | None  # the function whose definition holds it
    parts: tuple[str, ...] = ()  # for a command: it and the stages of its pipeline before it


@dataclass
class _Leaf:
    """A unit as an item reaches it, with the arguments of the calls on the way put in."""

    unit: _Unit
    texts: list[str]
    way: list[int]  # the lines the request passes: the item's line, helper lines that call on, the unit's line
    loops: list[int]  # the loops around those lines
    runs: int | None = 1  # how many times loops inside the helpers make it; None if the gate cannot count
    binds: dict = field(default_factory=dict)  # variable -> [(literal value or None, as written)] set on the way


@dataclass
class _Item:
    """Something annotations must cover: a label outside any function, or a call of a helper that holds one."""

    line: int
    what: str  # "the label at FILE:LINE" or "the call at FILE:LINE"
    positions: list[int]  # lines whose comment block directly above may hold its annotations
    needed: int  # how many namespaces it labels, so how many annotations it needs
    leaves: list[_Leaf]
    helpers: set[str] = field(default_factory=set)  # the helpers a call calls


@dataclass
class _Context:
    """One text being checked: its language, shell structure, helpers and sites."""

    shell: ShellText
    sites: list[Site]
    where_line: object  # index -> "FILE:LINE"
    language: str = "shell"
    helpers: set[str] = field(default_factory=set)  # functions that hold a site or call such a function

    def site_at(self, index: int) -> Site | None:
        return next((site for site in self.sites if site.line == index), None)

    def holds_site(self, index: int, command: str) -> bool:
        """True if the command, on line index, is where a site is."""
        site = self.site_at(index)
        return bool(
            LABEL_KEY in command or _VAR_KEY.search(command) or (site and site.value and site.value in command)
        )

    def levels_in(self, text: str, loops=(), binds=None) -> tuple[list[str], bool]:
        """Return the levels text names, as words, defaults or variables, and whether it holds a value the gate cannot read.

        A variable the gate cannot read still gives the levels written in
        what it is set to (`L="${L:-privileged}"`), as the least it can be.
        """
        levels, unknown = _written_levels(text), False
        for found in _REFERENCE.finditer(text):
            var = found.group("var")
            values = self.shell.values(var, loops, binds) if var else None
            if values is None:
                unknown = True
                levels += self.shell.hints(var, binds) if var else []
            else:
                levels += [value for value in values if value in LEVELS]
        return levels, unknown


_BLOCK_START = {
    "yaml": re.compile(r"^---(\s|$)"),
    "terraform": re.compile(r"^\s*(resource|data|module|locals|variable|output|provider)\b"),
}
_YAML_KEY_LINE = re.compile(r"^\s*(?:-\s+)?[\"']?[\w./-]+[\"']?\s*:(?:\s|$)")


def _enclosing_block(lines: list[str], index: int, language: str) -> list[int]:
    """Return the lines of the YAML document or the Terraform block that holds the line."""
    start = _BLOCK_START[language]
    first = next((j for j in range(index, -1, -1) if start.match(lines[j])), 0)
    end = next((j for j in range(index + 1, len(lines)) if start.match(lines[j])), len(lines))
    return list(range(first, end))


def _units(ctx: _Context) -> list[_Unit]:
    """Group the sites into labels.

    A site in a heredoc that holds YAML belongs to its YAML document, a site
    of a YAML or Terraform file to its document or block, and any other to
    its line (a `kubectl label`, or a command in a heredoc that `run` runs).
    """
    shell, groups = ctx.shell, {}
    yaml_start = _BLOCK_START["yaml"]
    for site in sorted(ctx.sites, key=lambda s: s.line):
        opener = shell.opener_of.get(site.line)
        line = shell.lines[site.line]
        if opener is not None and _YAML_KEY_LINE.match(line) and not _KUBECTL_LABEL.search(line):
            first, end = next((f, e) for o, f, e in shell.heredocs if o == opener and f <= site.line < e)
            start = max((j + 1 for j in range(first, site.line + 1) if yaml_start.match(shell.lines[j])), default=first)
            stop = next((j for j in range(site.line + 1, end) if yaml_start.match(shell.lines[j])), end)
            key, lines, kind = (opener, start), tuple(range(start, stop)), "yaml"
        elif opener is None and ctx.language in _BLOCK_START:
            block = _enclosing_block(shell.lines, site.line, ctx.language)
            key, lines, kind = ("block", block[0]), tuple(block), ctx.language
        else:
            start = shell.logical_start.get(site.line, site.line)
            key, lines, kind = ("line", start), (start,), "command"
        sites = groups.get(key, ((),))[0]
        groups[key] = (sites + (site,), lines, opener, kind)
    units = []
    for sites, lines, opener, kind in groups.values():
        function = shell.function_at(lines[0])
        if kind != "command":
            units.append(_Unit(sites, lines, opener, kind, function))
            continue
        for parts in _site_pipelines(ctx, lines[0]):
            units.append(_Unit(sites, lines, opener, kind, function, parts))
    return units


def _command_site(command: str) -> bool:
    """True if a command on its own is a site: a key or a level it cannot read, or a name above restricted."""
    return bool(line_sites(command, 0)) or any(
        use.level in ABOVE_RESTRICTED and not literal_name(use.namespace) for use in labels_in_shell(command + "\n", "")
    )


def _site_pipelines(ctx: _Context, index: int) -> list[tuple[str, ...]]:
    """Return, for each command on a logical line that is a site, it and the stages of its pipeline before it.

    The stages before it are where a command that reads its object from a
    pipe (`-f -`, jq) gets the namespace. A literal label beside it on the
    line is not part of it.
    """
    text = ctx.shell.logical_text.get(index, ctx.shell.lines[index])
    found, loose = [], []
    for pipeline in _shell_parts(text, pipes=False)[0]:
        commands = _shell_parts(pipeline)[0]
        for k, command in enumerate(commands):
            if _command_site(command):
                found.append(tuple(commands[: k + 1]))
            elif ctx.holds_site(index, command):
                loose.append(tuple(commands[: k + 1]))
    return found or loose or [(text,)]


def _unit_texts(ctx: _Context, unit: _Unit) -> list[str]:
    """Return the text of a unit: its command with the stages before it, or the lines of its document."""
    if unit.kind == "command":
        return list(unit.parts)
    return [ctx.shell.lines[j] for j in unit.lines]


def _namespace_names(node) -> list[str]:
    """Return the names of the Namespaces in parsed YAML, nested ones too."""
    names = []
    if isinstance(node, dict):
        meta = node.get("metadata")
        if node.get("kind") == "Namespace" and isinstance(meta, dict) and isinstance(meta.get("name"), str):
            names.append(meta["name"])
        for value in node.values():
            names += _namespace_names(value)
    elif isinstance(node, list):
        for item in node:
            names += _namespace_names(item)
    return names


def _leaf_targets(leaf: _Leaf) -> list[str] | None:
    """Return the words that name what a leaf labels, or None if only its whole text can say."""
    texts = leaf.texts
    if leaf.unit.kind == "yaml":
        names = _namespace_names(eb.load_documents("\n".join(texts) + "\n") or [])
        if not names:
            found = next((m for m in (re.match(r"^\s*name\s*:\s*(\S.*?)\s*$", t) for t in texts) if m), None)
            names = [found.group(1).strip("\"'")] if found else []
        return names
    if leaf.unit.kind == "terraform":
        names = [name for _, name, _, _ in _terraform_labels(texts)]
        if not names:
            found = next((m for m in (_TF_NAME.search(t) for t in texts) if m), None)
            names = [found.group("name") or found.group("expr")] if found else []
        return names
    found = [_label_targets(text) for text in texts]
    if all(targets is None for targets in found):
        return None
    return [word for targets in found if targets for word in targets]


def _leaf_names(ctx: _Context, leaf: _Leaf, namespace: str) -> bool:
    """True if the leaf labels the namespace: in its name field, after `ns`, or else as a word of its text."""
    shell, words = ctx.shell, _leaf_targets(leaf)
    if words is None:
        return any(shell.names(_outside_single_quotes(text), namespace, leaf.loops, leaf.binds) for text in leaf.texts)
    return any(namespace in shell.named_by(word, leaf.loops, leaf.binds) for word in words)


def _leaf_namespaces(ctx: _Context, leaf: _Leaf) -> set[str] | None:
    """Return the literal namespaces a leaf labels over all its runs, or None if the gate cannot say them all."""
    words = _leaf_targets(leaf)
    if not words:
        return None
    names: set[str] = set()
    for word in words:
        named = ctx.shell.named_by(word, leaf.loops, leaf.binds)
        if not named or not all(literal_name(name) for name in named):
            return None
        names |= named
    return names


def _needed(ctx: _Context, leaves: list[_Leaf], runs: int) -> int:
    """Return how many namespaces the leaves label: each one the gate can name once, and each other label run.

    A namespace labelled twice (enforce and warn, or in a loop over modes)
    needs one annotation; a label whose namespace the gate cannot name
    counts once for each time it runs.
    """
    known, other = set(), 0
    for leaf in leaves:
        names = _leaf_namespaces(ctx, leaf)
        if names is None:
            other += runs * leaf.runs * _leaf_count(leaf)
        else:
            known |= names
    return max(1, len(known) + other)


def _leaf_count(leaf: _Leaf) -> int:
    """Return how many namespaces a leaf labels each time it runs."""
    words = _leaf_targets(leaf)
    return max(1, len(words)) if words is not None and leaf.unit.kind == "command" else 1


def _leaf_levels(ctx: _Context, leaf: _Leaf) -> tuple[list[str], bool]:
    """Return the levels a leaf sends, and whether part of one is a value the gate cannot read."""
    levels, unknown, settings = [], False, False
    for text in leaf.texts:
        for _, value in label_settings(text):
            settings = True
            literal = _LITERAL_VALUE.match(value) or _MANAGED_VALUE.match(value)
            if literal:
                levels += _LEVEL_WORD.findall(literal.group(0).replace("{", " ").replace("}", " "))
                continue
            found, unread = ctx.levels_in(value, leaf.loops, leaf.binds)
            levels, unknown = levels + found, unknown or unread or not found
    if not settings:
        # A key the gate cannot read: every level and value on the label's
        # command counts, a level in a jq program too, and a jq program that
        # reads the environment is a value it cannot read.
        for text in leaf.texts:
            code = _outside_single_quotes(text) if leaf.unit.kind == "command" else text
            found, unread = ctx.levels_in(code, leaf.loops, leaf.binds)
            levels += found + _LEVEL_WORD.findall(text)
            unknown = unknown or unread or bool(_JQ_ENV.search(text))
    return levels, unknown


def _runs_of(shell: ShellText, loops: list[int], texts: list[str] | None = None) -> int | None:
    """Return how many times the loops run what they hold, or None if one of them cannot be counted.

    With texts, a loop counts only if they can differ from one of its runs
    to the next: they use its variable or one set inside it, or a parameter
    or command substitution, which could. A fixed call in a retry loop runs
    once as far as labels go, and a loop whose variable a call does not use
    labels the same namespaces again.
    """
    used, anything = set(), texts is None
    for text in texts or []:
        for found in _REFERENCE.finditer(text):
            if found.group("var") is None:
                anything = True
            used.add(found.group("var"))
    runs = 1
    for loop in set(loops):
        inside = {
            var for first, last in shell.loops if first == loop for j in range(first, last + 1)
            for var in shell.assigned_at.get(j, ())
        }  # fmt: skip
        for name, words in shell.loop_words.get(loop, [("", None)]):
            if not (anything or name in used or used & inside):
                continue
            if not words:  # not literal, or empty because the gate could not read it
                return None
            runs *= len(words)
    return runs


def _outer_runs(ctx: _Context, index: int, texts: list[str], what: str, problems: list[str]) -> int:
    """Return how many times the loops around a line make what it labels; 0 after reporting a loop it cannot count."""
    loops = ctx.shell.loops_around(index)
    runs = _runs_of(ctx.shell, loops, texts)
    if runs is None:
        loop = next(lp for lp in loops if _runs_of(ctx.shell, [lp], texts) is None)
        problems.append(
            f"{ctx.where_line(index)}: {NOT_LITERAL}: {what}, in a loop at {ctx.where_line(loop)} whose list "
            "the gate cannot count, so it cannot tell how many namespaces to expect; write the labels as literals"
        )
        return 0
    return runs


# `shift`, `shift N` or `set -- WORDS` as a command: they change what `$1`... are.
_SHIFT = re.compile(
    r"(?:^|(?<=[;&|{(\s]))(?:shift(?:[ \t]+(?P<n>\d+))?|set[ \t]+--(?P<words>[^;&|)}]*))(?=[ \t]*(?:[;&|)}]|$))"
)


def _helper_args(shell: ShellText, helper: str, args: list[str]):
    """Return each line of a helper with a call's arguments put in, and the arguments in effect at a place.

    `shift` and `set --` change the arguments for what follows them, on
    their line and on the lines after it.
    """
    texts, marks, now = {}, {}, list(args)
    for j in sorted(set(shell.lines_of(helper))):
        text = shell.inside_text(helper, j)
        steps, out, pos = [(0, now)], [], 0
        if j not in shell.opener_of:
            for found in _SHIFT.finditer(_shell_parts(text)[1]):
                out.append(_put_args(text[pos : found.end()], now))
                if found.group("words") is not None:
                    now = _tokens(_put_args(found.group("words"), now))
                else:
                    now = now[int(found.group("n") or 1) :]
                pos = found.end()
                steps.append((pos, now))
        out.append(_put_args(text[pos:], now))
        texts[j], marks[j] = "".join(out), steps

    def at(j: int, offset: int = 0) -> list[str]:
        return [a for o, a in marks.get(j, [(0, now)]) if o <= offset][-1]

    return texts, at


def _helper_binds(shell: ShellText, texts: dict[int, str], binds: dict) -> dict:
    """Return the variables a helper sets, its lines with the arguments put in, over those set on the way to it.

    A `local` (or `declare`) variable is the helper's own. A plain
    assignment may not run (`[ -n "$x" ] && lvl=...`), so the value it had
    before, on the way or in the script, stays one it can have.
    """
    local, declared = {}, set()
    for j in sorted(texts):
        code = _shell_parts(texts[j])[1]
        for part in _shell_parts(code)[0]:
            words = _tokens(part)
            for name in _sets_without_equals(words):
                local.setdefault(name, []).append((None, ""))
            if words[:1] and words[0] in ("local", "declare", "typeset"):  # every name it sets is the helper's
                declared.update(w.split("=", 1)[0].rstrip("+") for w in words[1:] if not w.startswith("-"))
        for var, value, raw in _assignments(code):
            local.setdefault(var, []).append((value, raw))
    merged = dict(binds)
    for var, entries in local.items():
        if var in declared:
            merged[var] = entries
        elif var in binds:
            merged[var] = entries + binds[var]
        elif var in shell.assigned or var in shell.unreadable:
            outer = [(value, value) for value in shell.assigned.get(var, ())]
            if var in shell.unreadable:
                outer += [(None, raw) for raw in shell.raw.get(var, [""])]
            merged[var] = entries + outer
        else:
            merged[var] = entries
    return merged


def _expand(
    ctx: _Context, units: dict, helper: str, args: list[str], way: list[int], loops: list[int], seen, binds=None
) -> list[_Leaf]:
    """Return the leaves a call of a helper reaches, with its arguments put in for `$1`, `$2` and so on.

    Each leaf keeps the variables the helpers on the way set, so `local
    ns="$1"` or `lvl="${2:-privileged}"` is read as the call sets it.
    """
    shell = ctx.shell
    if helper in seen or len(seen) > 8:
        return []
    own = set(shell.lines_of(helper))
    lines, at = _helper_args(shell, helper, args)
    binds = _helper_binds(shell, lines, binds or {})
    leaves = []
    for unit in units.get(helper, []):
        start = unit.lines[0]
        inner = [loop for loop in shell.loops_around(start) if loop in own]
        raw = shell.inside_text(helper, start)
        texts = [_put_args(text, at(start, max(0, raw.find(text)))) for text in _unit_texts(ctx, unit)]
        place = [unit.lines[0]] + ([unit.opener] if unit.opener is not None else [])
        runs = _runs_of(shell, inner, texts)
        leaves.append(_Leaf(unit, texts, way + place, loops + inner, runs, binds))
    for j in sorted(own):
        text = lines[j]
        inner = [loop for loop in shell.loops_around(j) if loop in own]
        for name, sub in shell.helper_calls(text, ctx.helpers):
            found = _expand(ctx, units, name, sub, way + [j], loops + inner, seen | {helper}, binds)
            runs = _runs_of(shell, inner, [text] + [t for f in found for t in f.texts])
            for leaf in found:
                leaf.runs = None if runs is None or leaf.runs is None else leaf.runs * runs
            leaves += found
    return leaves


def _label_items(ctx: _Context, units: list[_Unit], problems: list[str]) -> list[_Item]:
    """Return an item for each unit outside a function."""
    shell, items = ctx.shell, []
    for unit in units:
        if unit.function:
            continue
        site, start = unit.sites[0], unit.lines[0]
        opener = [unit.opener] if unit.opener is not None else []
        leaf = _Leaf(unit, _unit_texts(ctx, unit), [start] + opener, shell.loops_around(start))
        runs = _outer_runs(ctx, start, leaf.texts, site.reason, problems)
        if runs:
            items.append(_Item(
                site.line, f"the label at {ctx.where_line(site.line)}",
                [start] + [s.line for s in unit.sites] + opener + shell.loops_around(start), _needed(ctx, [leaf], runs),
                [leaf],
            ))  # fmt: skip
    return items


def _call_items(ctx: _Context, units: list[_Unit], problems: list[str]) -> list[_Item]:
    """Return an item for each call of a helper from outside the helpers; report helpers nothing calls."""
    shell = ctx.shell
    if not ctx.helpers:
        return []
    holders = set(ctx.helpers)
    changed = True
    while changed:  # a function that calls a helper is a helper too
        changed = False
        for name in set(shell.functions) - ctx.helpers:
            if any(shell.calls(shell.inside_text(name, j), ctx.helpers) for j in shell.lines_of(name)):
                ctx.helpers.add(name)
                changed = True
    by_helper: dict[str, list[_Unit]] = {}
    for unit in units:
        if unit.function:
            by_helper.setdefault(unit.function, []).append(unit)
    inside = {j for name in ctx.helpers for j in shell.lines_of(name)}
    items, called = [], Counter()
    for index, text in _logical_lines(shell.lines):
        if _is_comment(shell.lines[index]):
            continue
        if index in inside:
            text = shell.after_definition(index)  # `f() { ...; }; f a` calls f after its definition
        calls = list(shell.helper_calls(text, ctx.helpers)) if text else []
        if not calls:
            continue
        called.update(name for name, _ in calls)
        names = ", ".join(sorted({name for name, _ in calls}))
        loops = shell.loops_around(index)
        leaves = [
            leaf for name, args in calls for leaf in _expand(ctx, by_helper, name, args, [index], loops, frozenset())
        ]  # fmt: skip
        if any(leaf.runs is None for leaf in leaves):
            problems.append(
                f"{ctx.where_line(index)}: {NOT_LITERAL}: it calls {names}, which labels in a loop whose list the "
                "gate cannot count, so it cannot tell how many namespaces to expect; write the labels as literals"
            )
            continue
        own = [c for c in _shell_parts(text)[0] if shell.calls(c, ctx.helpers)]
        runs = _outer_runs(
            ctx, index, own + [t for leaf in leaves for t in leaf.texts], f"it calls {names}, whose level is not a literal",
            problems,
        )  # fmt: skip
        if not runs:
            continue
        opener = shell.opener_of.get(index)
        needed = _needed(ctx, leaves, runs)
        items.append(_Item(
            index, f"the call at {ctx.where_line(index)}", [index] + ([opener] if opener is not None else []) + loops,
            needed, leaves, {name for name, _ in calls},
        ))  # fmt: skip
    for helper in sorted(holders - _reach(shell, set(called), ctx.helpers)):
        site = next(s for s in ctx.sites if s.line in shell.lines_of(helper))
        problems.append(
            f"{ctx.where_line(site.line)}: {NOT_LITERAL}: {site.reason}, in `{helper}`, which nothing in this "
            "text calls, so no call can be annotated; write the label as a literal"
        )
    return items


def _prints_manifest(words: list[str]) -> bool:
    """True if a kubectl command prints its object (`-o yaml`), which a later command could apply; `-o name` does not."""
    for k, word in enumerate(words):
        if word in ("-o", "--output"):
            value = words[k + 1] if k + 1 < len(words) else ""
        elif _OUTPUT_FLAG.match(word):
            value = word.split("=", 1)[1] if "=" in word else word[2:]
        else:
            continue
        if value.lstrip("=") != "name":
            return True
    return False


_RUNNER_HEADS = frozenset({"timeout", "env", "nice", "nohup", "command", "exec", "sudo", "stdbuf", "setsid", "time"})


def _request_kind(ctx: _Context, pipeline: str) -> str | None:
    """Say what a pipeline's writes do: "sent", "dry" (all of them dry runs), or None if it has none.

    A kubectl write is a dry run if it carries `--dry-run` (client or
    server) and prints no manifest, which a later command could apply;
    `--local` writes nothing. A command the gate does not know (`$K`, a
    tool from elsewhere) may send, so it counts as sent. Helpers and the
    functions of this text are followed separately, and commands known to
    leave their input alone (grep, jq, cat) send nothing.
    """
    kind = None
    for stage in _shell_parts(pipeline)[0]:
        words, k = _tokens(stage), 0
        while k < len(words):
            redirect = _REDIRECT.match(words[k])
            if words[k] in _SHELL_WORDS or _WORD_ASSIGNMENT.match(words[k]):
                k += 1
            elif redirect:
                k += 1 if redirect.group("target") else 2
            elif words[k] in _RUNNER_HEADS:
                k += 1
                while k < len(words) and (words[k].startswith("-") or re.fullmatch(r"[\d.]+[smhd]?", words[k])):
                    k += 1
            else:
                break
        if k >= len(words):
            continue
        head = words[k].rsplit("/", 1)[-1]
        if head not in ("kubectl", "oc"):
            if words[k] in ctx.helpers or words[k] in ctx.shell.functions or head in _INERT:
                continue
            return "sent"
        rest, verb, skip = words[k + 1 :], None, False
        for word in rest:
            if skip:
                skip = False
            elif word.startswith("-"):
                skip = word in _KUBECTL_VALUE_FLAGS
            else:
                verb = word
                break
        if verb not in _WRITE_VERBS or "--local" in rest:
            continue
        if any(_DRY_FLAG.match(w) for w in rest) and not _prints_manifest(rest):
            kind = kind or "dry"
        else:
            return "sent"
    return kind


def _leaf_dry(ctx: _Context, leaf: _Leaf) -> bool:
    """True if the request that sends a leaf is a dry run: one write on its way is, and none sends."""
    shell = ctx.shell
    way = set(leaf.way) | {shell.opener_of[j] for j in leaf.way if j in shell.opener_of}
    if leaf.unit.kind == "yaml":
        way -= set(leaf.unit.lines)  # the document is data, not a command
    way = {shell.logical_start.get(j, j) for j in way}
    kinds = [
        _request_kind(ctx, pipeline)
        for j in sorted(way)
        for pipeline in _shell_parts(shell.logical_text.get(j, shell.lines[j]), pipes=False)[0]
        if shell.calls(pipeline, ctx.helpers) or ctx.holds_site(j, pipeline) or "<<" in pipeline
    ]
    return "dry" in kinds and "sent" not in kinds


def _loop_word(ctx: _Context, item: _Item, namespace: str) -> str | None:
    """Return a quoted word of a loop around the item that names the namespace and a level (`"$NS privileged"`)."""
    shell = ctx.shell
    loops = shell.loops_around(item.line)
    for loop in loops:
        for word in (w for _, words in shell.loop_words.get(loop, []) for w in words or []):
            if re.search(r"\s", word) and shell.names(word, namespace, loops) and _LEVEL_WORD.search(word):
                return word
    return None


def verify_annotation(ctx: _Context, item: _Item, note: Annotation) -> str | None:
    """Return why the annotation does not describe the item, or None if it does.

    The namespace must be one a leaf of the item labels, read where the
    label is written with the calls' arguments put in (or a loop's quoted
    word that names it and its level). The level must be the one those
    leaves send; where part of it is a value the gate cannot read, any level
    at least the ones it can read, but not `none`. `dry-run` is needed
    exactly when every request that sends it is a dry run.
    """
    shell = ctx.shell
    matching = [leaf for leaf in item.leaves if _leaf_names(ctx, leaf, note.namespace)]
    if matching:
        levels, unknown = [], False
        for leaf in matching:
            found, unread = _leaf_levels(ctx, leaf)
            levels, unknown = levels + found, unknown or unread
    else:
        word = _loop_word(ctx, item, note.namespace)
        if word is None:
            return f"it names {note.namespace}, which {item.what} does not name where it labels a namespace"
        matching = item.leaves
        levels, unknown = ctx.levels_in(word, shell.loops_around(item.line))
    least = _most_permissive(levels)
    exact = None if unknown else least or "none"
    if exact is not None and note.level != exact:
        return f"it says {note.level} for {note.namespace}, but {item.what} gives it {exact}"
    if exact is None and note.level == "none":
        return (
            f"the gate cannot read the level {item.what} gives {note.namespace}, so the annotation must say "
            "which it is: restricted, baseline or privileged"
        )
    if exact is None and least and LEVELS[note.level] < LEVELS[least]:
        return f"it says {note.level} for {note.namespace}, but {item.what} gives it at least {least}"
    dry = bool(matching) and all(_leaf_dry(ctx, leaf) for leaf in matching)
    if note.dry_run != dry:
        return f"{item.what} {'is' if dry else 'is not'} a dry run, so the annotation must {'' if dry else 'not '}say {DRY_RUN}"
    return None


def _match(ctx: _Context, items: list[_Item], notes: list[Annotation], problems: list[str]) -> list[LabelUse]:
    """Give each item its annotations; report items short of them or with too many, and annotations that fit nothing."""
    lines, by_line = ctx.shell.lines, {note.line: note for note in notes}
    granted: dict[int, Annotation] = {}
    misfit: dict[int, str] = {}
    for item in items:
        above = sorted({j for p in item.positions for j in _comment_block_above(lines, p) if j in by_line})
        fitting = []
        for note in (by_line[j] for j in above):
            reason = verify_annotation(ctx, item, note)
            if reason is None:
                fitting.append(note)
                granted[note.line] = note
            else:
                misfit.setdefault(note.line, reason)
        fits = {note.namespace for note in fitting}
        if len(fitting) > item.needed:
            problems.append(
                f"{ctx.where_line(item.line)}: {len(fitting)} registry annotations fit {item.what}, which labels "
                f"{item.needed} namespace(s); keep one for each namespace it labels"
            )
        if len(fits) >= item.needed:
            continue
        site = ctx.site_at(item.line)
        why = site.reason if site else f"it calls {', '.join(sorted(item.helpers))}, whose level is not a literal"
        if fits or item.needed > 1:
            why += f" ({len(fits)} of the {item.needed} namespaces it labels are annotated)"
        problems.append(
            f"{ctx.where_line(item.line)}: {NOT_LITERAL}: {why}; write the label as a literal, or put "
            "`# registry: NAMESPACE LEVEL` (`dry-run` after it for a dry run) on a comment line directly above, "
            "one for each namespace it labels"
        )
    for note in notes:
        if note.line not in granted:
            reason = misfit.get(note.line, "it is not directly above a call or a label the gate cannot read")
            problems.append(
                f"{ctx.where_line(note.line)}: the registry annotation for {note.namespace} does not fit: {reason}"
            )
    return [
        LabelUse(note.namespace, "annotation", note.level, ctx.where_line(note.line))
        for note in granted.values()
        if note.level != "none" and not note.dry_run
    ]


def _find_sites(lines: list[str], language: str, shell: ShellText) -> list[Site]:
    sites = [site for index, line in enumerate(lines) for site in line_sites(line, index)]
    if language == "yaml":
        return sites + _yaml_name_sites(lines, 0, len(lines))
    if language == "terraform":
        return sites + _terraform_name_sites(lines)
    sites += _shell_name_sites(lines)
    for _, first, end in shell.heredocs:
        sites += _yaml_name_sites(lines, first, end)
    return sites


def check_literals(lines: list[str], language: str, where_line) -> tuple[list[LabelUse], list[str], list[Site]]:
    """Find the labels in one text that are not literals; return the uses its annotations grant, problems and sites.

    language is "yaml", "terraform" or "shell". A site in a shell function
    makes the function a helper, and so does a function that calls a helper.
    Each call of a helper from outside the helpers needs annotations, and so
    does each site outside a function.
    """
    text = "\n".join(lines)
    if not _may_label(text):
        return [], [], []
    shell = ShellText(lines, shell=language == "shell")
    sites = _find_sites(lines, language, shell)
    notes, problems = parse_annotations(lines, where_line)
    if not sites and not notes:
        return [], problems, sites
    ctx = _Context(shell, sites, where_line, language)
    units = _units(ctx)
    ctx.helpers = {unit.function for unit in units if unit.function}
    items = _label_items(ctx, units, problems) + _call_items(ctx, units, problems)
    return _match(ctx, items, notes, problems), problems, sites


def _may_label(text: str) -> bool:
    """True if a text can hold a label or an annotation: it names the key, a `$VAR/MODE` key or `registry:`."""
    return LABEL_KEY in text or bool(_VAR_KEY.search(text) or _ANNOTATION_ANYWHERE.search(text))


def _split_literal(uses: list[LabelUse]) -> tuple[list[LabelUse], list[LabelUse]]:
    """Split uses into those with a literal namespace and level, and the rest."""
    kept = [u for u in uses if u.level in LEVELS and literal_name(u.namespace)]
    return kept, [u for u in uses if u not in kept]


def unexplained(dropped: list[LabelUse], sites: list[Site], where: str) -> list[str]:
    """Report each use a reader found with a level or a name that is not a literal and no site accounts for."""
    problems = []
    levels = {s.value for s in sites if s.kind == "level"}
    names = {s.value for s in sites if s.kind == "name"}
    for use in dropped:
        if use.level not in LEVELS and _bare(use.level) not in levels:
            problems.append(f"{use.where or where}: {NOT_LITERAL}: namespace {use.namespace} has {use.mode}={use.level}")
        elif use.level in ABOVE_RESTRICTED and not literal_name(use.namespace) and use.namespace not in names:
            problems.append(
                f"{use.where or where}: {NOT_LITERAL}: the namespace name `{use.namespace}` labelled {use.level} "
                "is not a literal"
            )
    return problems


def _language(path: Path, fence: str | None = None) -> str:
    if fence is not None:
        return "yaml" if fence in eb.YAML_LANGS else "terraform" if fence in ("hcl", "terraform", "tf") else "shell"
    suffix = path.suffix.lower()
    return "yaml" if suffix in (".yaml", ".yml") else "terraform" if suffix == ".tf" else "shell"


def literal_check(path: Path, text: str, where: str) -> tuple[list[LabelUse], list[str], list[Site]]:
    """Run check_literals over a file, or over each fence of a chapter that is not output or Rego."""
    if path.suffix.lower() != ".md":
        lines = text.split("\n")
        return check_literals(lines, _language(path), lambda i: f"{where}:{i + 1}")
    uses, problems, sites = [], [], []
    for language, line, previous, body in eb.fences(text):
        if previous == eb.OUTPUT_MARKER or language == "rego":
            continue
        found = check_literals(body.split("\n"), _language(path, language), lambda i, at=line: f"{where}:{at + 1 + i}")
        uses += found[0]
        problems += found[1]
        sites += found[2]
    return uses, problems, sites


def _literal_exempt(path: Path, kustomize_dirs: set[Path]) -> str | None:
    """Say why a file is not read for non-literal labels, or None.

    Captured output (an evidence transcript) shows what a script printed,
    and the script is read. Rego only evaluates labels. A manifest of a
    Kustomize directory is read through its rendered overlay; a script
    there is read like any other.
    """
    suffix = path.suffix.lower()
    if suffix == ".txt" and "evidence" in path.parts:
        return "output"
    if suffix == ".rego":
        return "rego"
    if suffix in (".yaml", ".yml") and any(parent in kustomize_dirs for parent in path.parents):
        return "kustomize"
    return None


def _read_markdown(text: str, where: str) -> tuple[list[LabelUse], Counter]:
    uses: list[LabelUse] = []
    hits: Counter = Counter()
    for language, line, previous, body in eb.fences(text):
        if previous == eb.OUTPUT_MARKER:
            continue  # captured output, not something a reader applies
        here = f"{where}:{line}"
        hits += hits_above_restricted(body)
        if language in eb.YAML_LANGS:
            uses += labels_in_documents(eb.load_documents(body) or [], here)
            continue
        if language in ("hcl", "terraform", "tf"):
            uses += labels_in_terraform(body, here)
            continue
        uses += labels_in_shell(body, here)
        for piece in eb.heredocs(body)[0]:
            uses += labels_in_documents(eb.load_documents(piece) or [], here)
    return uses, hits


def _read_file(path: Path, text: str, where: str) -> tuple[list[LabelUse], Counter]:
    suffix = path.suffix.lower()
    if suffix == ".md":
        return _read_markdown(text, where)
    hits = hits_above_restricted(text)
    if suffix in (".yaml", ".yml"):
        return labels_in_documents(eb.load_documents(text) or [], where), hits
    if suffix == ".tf":
        return labels_in_terraform(text, where), hits
    uses = labels_in_shell(text, where)
    for piece in eb.heredocs(text)[0]:
        uses += labels_in_documents(eb.load_documents(piece) or [], where)
    return uses, hits


def _text_files(root: Path):
    """Yield the files under root that can hold a label, not chart templates."""
    for path in gr.walk(root):
        parts = path.relative_to(root).parts
        if gr.is_chart_template(path):
            continue
        yield path


def scan_labels(root: Path, work: Path, helm: str = "helm", kubectl: str = "kubectl") -> TreeScan:
    """Read every Pod Security label under root; render the charts and overlays there too."""
    root = Path(root)
    uses: list[LabelUse] = []
    unattached: list[str] = []
    nonliteral: list[str] = []
    files = list(_text_files(root))
    kustomize_dirs = {p.parent for p in files if p.name in gr.KUSTOMIZATION_FILES}
    for path in files:
        try:
            if path.stat().st_size > MAX_FILE_BYTES:
                continue
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if not _may_label(text):
            continue
        where = path.as_posix()
        file_uses, hits = _read_file(path, text, where)
        exempt = _literal_exempt(path, kustomize_dirs)
        if exempt == "kustomize":  # judged by its rendered overlay; its own uses count as they are written
            uses += file_uses
        else:
            granted, problems, sites = ([], [], []) if exempt else literal_check(path, text, where)
            kept, dropped = _split_literal(file_uses)
            uses += kept + granted
            nonliteral += problems + unexplained(dropped, sites, where)
        attached = Counter((u.mode, u.level) for u in file_uses if u.level in ABOVE_RESTRICTED and not u.also)
        missing = hits - attached
        if +missing:
            listed = ", ".join(f"{mode}={level}" for (mode, level), n in sorted(missing.items()) if n > 0)
            unattached.append(
                f"{where}: {sum(missing.values())} label(s) above restricted ({listed}) could not be attached "
                "to a namespace; write them in a Namespace manifest, a `kubectl label` command or a "
                "Terraform namespace so the registry can see them"
            )
    try:
        renders = []
        for chart in gr.find_charts(root):
            renders += [gr.render_chart(chart, v, helm) for v in (None, *gr.values_files(chart))]
        renders += [gr.render_overlay(o, kubectl) for o in gr.find_overlays(root)]
    except gr.RenderUnavailable as exc:
        raise ControlError(str(exc)) from exc
    for rendered in renders:
        where = f"{rendered.origin.as_posix()} [{rendered.label}]"
        if not rendered.ok:
            unattached.append(f"{where}: {rendered.failure_note}: {rendered.text}; its namespaces could not be read")
            continue
        kept, dropped = _split_literal(labels_in_documents(eb.load_documents(rendered.text) or [], where))
        uses += kept
        nonliteral += unexplained(dropped, [], where)
    return TreeScan(uses, unattached, nonliteral)


# --- the namespace registry ---------------------------------------------------


def load_namespace_registry(
    path: Path, today: date, guide_root: Path, missing_ok: bool = False
) -> NamespaceRegistry:
    """Read the namespace registry; judge each entry as of today."""
    registry = NamespaceRegistry(path=Path(path))
    data = sr.read_yaml(path, missing_ok)
    if data is None:
        return registry
    if not isinstance(data, dict) or set(data) - {"exceptions"}:
        registry.problems.append("the file must hold one key, `exceptions`, a list of entries")
        return registry
    items = data.get("exceptions")
    if items is None:
        return registry
    if not isinstance(items, list):
        registry.problems.append("`exceptions` must be a list of entries")
        return registry
    seen: set[str] = set()
    for number, item in enumerate(items, 1):
        if not isinstance(item, dict):
            registry.problems.append(f"entry {number} is not a mapping")
            continue
        problems: list[str] = []
        namespace = item.get("namespace")
        namespace = namespace.strip() if isinstance(namespace, str) else ""
        if not _NAMESPACE_NAME.fullmatch(namespace) or len(namespace) > 63:
            problems.append(f"namespace {namespace!r} is not a Kubernetes namespace name")
        level = item.get("level")
        if level == "restricted":
            problems.append("level restricted is the guide's baseline, not an exception")
        elif level not in ABOVE_RESTRICTED:
            problems.append(f"level {level!r} must be baseline or privileged")
        for key, advice in (
            ("reason", "say why the namespace needs more than restricted"),
            ("upstream", "cite the upstream document that demands it (or the Pod Security Standards page for a lab)"),
        ):
            value = item.get(key)
            if not (isinstance(value, str) and value.strip()):
                problems.append(f"{key} is missing: {advice}")
        chapter = item.get("chapter")
        if not (isinstance(chapter, str) and chapter.strip()):
            problems.append("chapter is missing: name the chapter that explains the exception")
        elif not (Path(guide_root) / chapter.strip()).is_file():
            problems.append(f"chapter {chapter!r} is not a file under {Path(guide_root).as_posix()}")
        reason = sr.date_problem(item.get("expires"), today, "expires")
        if reason:
            problems.append(reason)
        if namespace in seen:
            registry.problems.append(f"namespace {namespace} is registered twice")
        seen.add(namespace)
        registry.entries.append(
            NamespaceEntry(namespace, str(level), tuple(problems), chapter.strip() if isinstance(chapter, str) else "")
        )
    return registry


def usable_exceptions(registry: NamespaceRegistry) -> dict[str, NamespaceEntry]:
    """Map each namespace to the entry another gate may rely on.

    An entry with any problem (expired, too far out, no reason, no citation,
    no such chapter) grants nothing. Neither does a namespace registered twice:
    two entries may disagree on the level, and the gate cannot tell which one
    was meant.
    """
    copies = Counter(entry.namespace for entry in registry.entries)
    return {
        entry.namespace: entry
        for entry in registry.entries
        if not entry.problems and copies[entry.namespace] == 1
    }


def found_namespaces(scan: TreeScan) -> dict[str, tuple[str, list[str]]]:
    """Map each namespace labelled above restricted to its most permissive level and where."""
    found: dict[str, tuple[str, list[str]]] = {}
    for use in scan.uses:
        if use.level not in ABOVE_RESTRICTED:
            continue
        level, wheres = found.get(use.namespace, ("baseline", []))
        found[use.namespace] = (use.level if LEVELS[use.level] > LEVELS[level] else level, wheres + [use.where])
    return found


def namespace_problems(scan: TreeScan, registry: NamespaceRegistry) -> list[str]:
    """Compare the labels found with the registry, both ways; return what is out of step."""
    problems = [f"{registry.path}: {p}" for p in registry.problems]
    for entry in registry.entries:
        problems += [f"{registry.path}: namespace {entry.namespace}: {p}" for p in entry.problems]
    found = found_namespaces(scan)
    registered = {e.namespace: e for e in reversed(registry.entries)}
    for namespace, (level, wheres) in sorted(found.items()):
        entry = registered.get(namespace)
        more = f" (and {len(wheres) - 1} more)" if len(wheres) > 1 else ""
        if entry is None:
            problems.append(
                f"namespace {namespace} is labelled {level} in {wheres[0]}{more} but is not registered in "
                f"{registry.path}; add an entry with its reason, upstream citation, chapter and expiry"
            )
        elif entry.level != level:
            problems.append(
                f"namespace {namespace} is registered as {entry.level} but {wheres[0]}{more} labels it {level}"
            )
    for entry in registry.entries:
        if entry.namespace not in found:
            problems.append(
                f"namespace {entry.namespace} is registered as {entry.level} but is no longer labelled above "
                f"restricted anywhere in the guide; remove the entry from {registry.path}"
            )
    return problems + scan.unattached + scan.nonliteral


# --- the scanner registry -----------------------------------------------------


def trivy_fs_findings(paths, scanners, trivy: str = "trivy") -> list[tuple[str, str]]:
    """Run `trivy fs` without any ignore file; return (path, id) for every finding.

    An explicit empty ignore file and an empty config file keep a stray
    `.trivyignore` or `trivy.yaml` from hiding a finding. Each path is named
    as the caller wrote it, with Trivy's own relative target joined on.
    """
    findings: list[tuple[str, str]] = []
    with tempfile.TemporaryDirectory(prefix="registry-gate-") as tmp:
        empty = Path(tmp) / "empty.yaml"
        empty.write_text("", encoding="utf-8")
        for path in paths:
            cmd = [
                trivy, "fs", "--quiet", "--format", "json", "--scanners", ",".join(scanners),
                "--severity", SEVERITIES, "--ignorefile", str(empty), "--config", str(empty),
                *[f"--skip-dirs={d}" for d in TRIVY_SKIP], str(path),
            ]  # fmt: skip
            try:
                proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
            except OSError as exc:
                raise ControlError(f"cannot run trivy: {exc}") from exc
            if proc.returncode != 0:
                raise ControlError(f"trivy exited {proc.returncode}: {proc.stderr.strip()[:500]}")
            try:
                report = json.loads(proc.stdout)
            except json.JSONDecodeError as exc:
                raise ControlError(f"trivy printed no JSON: {exc}") from exc
            for result in report.get("Results") or []:
                target = sr.norm_path(f"{path}/{result['Target']}")
                for item in result.get("Misconfigurations") or []:
                    if item.get("Status") == "FAIL":
                        findings.append((target, item["ID"]))
                findings += [(target, v["VulnerabilityID"]) for v in result.get("Vulnerabilities") or []]
                findings += [(target, s["RuleID"]) for s in result.get("Secrets") or []]
                findings += [(target, lic["Name"]) for lic in result.get("Licenses") or []]
    return findings


def gate_view(root: Path, also: list[str], work: Path, helm: str, kubectl: str, trivy: str, failed_renders: list[str]):
    """Return (path, id, rendered) for every misconfiguration the static gate sees without the registry.

    A chart or overlay that did not render has no findings to show. Each one is
    added to `failed_renders` with its reason, so that an entry about it is not
    taken for a stale one.
    """
    (work / "render").mkdir(parents=True, exist_ok=True)
    blocks = eb.extract(root, work / "blocks")
    also_blocks = sg._also_blocks(also, work / "render", helm, kubectl)
    failed_renders += [
        f"{b.chapter}: {b.note}" for b in also_blocks if b.source in sg.RENDERED_SOURCES and b.klass == eb.UNPARSEABLE
    ]
    blocks += also_blocks
    scans = sg.scan_files([Path(b.path) for b in blocks], trivy)
    guide_root = Path(root).as_posix()
    view = []
    for block in blocks:
        scan = sg.effective_scan(block, scans[Path(block.path)])
        target = sg.registry_target(block, guide_root)
        view += [(target, i, block.source in sg.RENDERED_SOURCES) for i in scan.failed]
    return view


def entry_matches(entry: sr.Entry, findings) -> bool:
    """True if one finding, (path, id, rendered), has the entry's id at one of its paths."""
    wanted = sr.normalise_id(entry.id)
    return any(
        sr.normalise_id(found_id) == wanted and any(sr.path_matches(p, target, within) for p in entry.paths)
        for target, found_id, within in findings
    )


def stale_entries(entries, gate_view, scan, trivy: str = "trivy") -> list[sr.Entry]:
    """Return the entries that no finding, read without the ignore file, still matches.

    `gate_view` is a list of (path, id, rendered), or a function that returns
    one; it is called only if a misconfiguration entry needs it. The remaining
    entries are tried against `trivy fs` over each `scan` path.
    """
    stale: list[sr.Entry] = []
    view: list | None = None
    fs_cache: dict[str, list] = {}
    for entry in entries:
        if not entry.id or not entry.paths:
            continue  # unsound; reported as such
        if sr.is_govulncheck(entry):
            continue  # ci_run.py proves it is used
        if entry.section == sr.MISCONFIGURATIONS:
            if view is None:
                view = gate_view() if callable(gate_view) else gate_view
            if entry_matches(entry, view):
                continue
        scanner = SCANNER_OF[entry.section]
        if scanner not in fs_cache:
            fs_cache[scanner] = [(t, i, False) for t, i in trivy_fs_findings(scan, [scanner], trivy)]
        if not entry_matches(entry, fs_cache[scanner]):
            stale.append(entry)
    return stale


def stray_ignore_files(scan_paths, registry_path: Path) -> list[str]:
    """Return a message for every Trivy ignore file other than the registry."""
    own = Path(registry_path).resolve()
    problems = []
    for root in scan_paths:
        for here, dirs, files in os.walk(root):
            dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS | PRUNE_DIRS)
            for name in files:
                path = Path(here) / name
                if name in IGNORE_FILE_NAMES and path.resolve() != own:
                    problems.append(
                        f"{path.as_posix()}: a Trivy ignore file outside the registry; move the exception "
                        f"into {registry_path} with its statement and expiry"
                    )
    return problems


def scanner_problems(
    registry: sr.Registry, view, scan, trivy: str, failed_renders: list[str], root: Path = Path("full-guide")
) -> list[str]:
    """Return what is wrong with the scanner registry.

    `view` fills `failed_renders` when it is called. While a render failed, a
    misconfiguration entry without a finding still fails the gate, but the
    message names the render and says to fix it first: the finding may be in
    what could not be read.
    """
    problems = [f"{registry.path}: {p}" for p in registry.problems]
    accepted: set[tuple[str, str]] = set()
    for entry in registry.entries:
        found = [*entry.problems, *(sr.module_problems(entry, root) if sr.is_govulncheck(entry) else [])]
        if sr.is_govulncheck(entry):
            # govulncheck would read only one of the two, so the other's date and statement count for nothing.
            keys = {(entry.id, sr.norm_path(path)) for path in entry.paths}
            found += [f"a second entry for {path}: keep one" for _, path in sorted(keys & accepted)]
            accepted |= keys
        problems += [f"{registry.path}: {entry.section} {entry.id or '(no id)'}: {p}" for p in found]
    stale = stale_entries(registry.entries, view, scan, trivy)
    if any(entry.section == sr.MISCONFIGURATIONS for entry in stale):
        problems += [f"{r}; its findings could not be read" for r in failed_renders]
    for entry in stale:
        name = f"{registry.path}: {entry.section} {entry.id} at {', '.join(entry.paths)}"
        if failed_renders and entry.section == sr.MISCONFIGURATIONS:
            problems.append(
                f"{name} matches no finding, but {len(failed_renders)} chart(s) or overlay(s) did not render, so "
                "the finding may be hidden; fix the render (or run again if a download failed) before you "
                "change the entry"
            )
        else:
            problems.append(f"{name} matches no finding without the ignore file; remove the entry or correct its paths")
    return problems


# --- the command line ---------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", default="full-guide", type=Path, help="the guide: chapters and examples/")
    parser.add_argument("--also", action="extend", nargs="+", default=[], metavar="PATH", help="example trees the static gate reads")
    parser.add_argument("--scan", action="extend", nargs="+", default=[], metavar="PATH", help="trees `trivy fs` reads (default .)")
    parser.add_argument("--namespace-registry", type=Path, metavar="FILE")
    parser.add_argument("--scanner-registry", type=Path, metavar="FILE")
    parser.add_argument("--report", type=Path)
    parser.add_argument("--today", help="YYYY-MM-DD, to repeat a run as of another day")
    parser.add_argument("--helm", default="helm")
    parser.add_argument("--kubectl", default="kubectl")
    parser.add_argument("--trivy", default="trivy")
    args = parser.parse_args(argv)
    try:
        today = date.fromisoformat(args.today) if args.today else date.today()
        return run(args, today)
    except (ControlError, sr.RegistryError, ValueError) as exc:
        print(f"registry gate aborted: {exc}", file=sys.stderr)
        return 2


def run(args: argparse.Namespace, today: date) -> int:
    if not args.root.is_dir():
        raise ControlError(f"--root {args.root} is not a directory")
    namespace_path = args.namespace_registry or DEFAULT_NAMESPACE_REGISTRY
    scanner_path = args.scanner_registry or sr.DEFAULT_PATH
    namespaces = load_namespace_registry(
        namespace_path, today, args.root, missing_ok=args.namespace_registry is None
    )
    scanner = sr.load(scanner_path, today, missing_ok=args.scanner_registry is None)
    scan_paths = args.scan or ["."]

    # The label scan and the scanner view read the same charts and overlays.
    with tempfile.TemporaryDirectory(prefix="registry-gate-") as tmp, gr.reuse_renders():
        work = Path(tmp)
        scan = scan_labels(args.root, work / "labels", args.helm, args.kubectl)
        if not any(u.level == "restricted" for u in scan.uses):
            raise ControlError(
                f"found no `restricted` namespace label under {args.root}; the guide's own namespaces are "
                "restricted, so the label reader has stopped seeing them and a pass would mean nothing"
            )
        problems = namespace_problems(scan, namespaces)
        failed_renders: list[str] = []
        problems += scanner_problems(
            scanner,
            lambda: gate_view(args.root, args.also, work / "view", args.helm, args.kubectl, args.trivy, failed_renders),
            scan_paths,
            args.trivy,
            failed_renders,
            args.root,
        )
        problems += stray_ignore_files(scan_paths, scanner_path)

    for problem in problems:
        print(f"registry: {problem}")
    above = found_namespaces(scan)
    print(
        f"registry gate: {len(namespaces.entries)} namespace exception(s) against {len(above)} namespace(s) "
        f"labelled above restricted, {len(scanner.entries)} scanner exception(s); "
        + (f"{len(problems)} problem(s)" if problems else "in step")
    )
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(
            json.dumps(
                {
                    "problems": problems,
                    "namespaces": [
                        {"namespace": n, "level": level, "where": sorted(set(wheres))}
                        for n, (level, wheres) in sorted(above.items())
                    ],
                    "scanner_entries": len(scanner.entries),
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
