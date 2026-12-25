"""Show the glossary in the text: mark the first use of a term in a chapter.

A marked term is a link to its row in Appendix B, so it works without
JavaScript. At the end of the page stand the definitions of the terms marked on
it, and no others. javascripts/meanings.js opens one next to its term.

What is marked, and what is not:
  - only running text: not headings, links, code, table heads, the first column
    of a table, diagrams, <details>, or the sections in QUIET;
  - not a term that the chapter itself is the place to read about (Appendix B
    says which that is), or that is in the chapter's title;
  - each term once per chapter, and at most PER_SECTION terms under one heading.
    When there are more, the ones that fewer chapters use come first, and the
    others wait for their next use further down.

The short view of a chapter closes sections (tools/essentials). A term that is
marked in a closed one is marked once more where it first stands in the text
that stays. That second mark is plain text in the full view.

Which words count as a use of a term: see `forms`.
"""

from __future__ import annotations

import collections
import re
from dataclasses import dataclass

import glossary

PER_SECTION = 3
QUIET = re.compile(r"^(test your understanding|further reading|rebuild it)", re.I)

# Everyday words that are also names in Kubernetes. The guide writes the name
# with a capital, so one counts only with a capital, and only inside a sentence:
# "behind the Service", not "the service", and not "Service is good here".
EVERYDAY = set("""
    atlantis binding capsule chainsaw chart cohort composition deployment endpoints flux gateway
    hubble ingress job litmus multus node operator pod pooler role rollout secret service taint
    tilt tracing vault volcano volume
""".split())
# Written with a capital in Appendix B, and in the text mostly without one.
SMALL_TOO = set("""
    attestation authentication authorization autoscaling checkpointing descheduler eviction
    finalizer impersonation namespace observability preemption runbook toleration
""".split())
# Never marked. Every chapter uses them, or the word mostly means something else
# than its row in Appendix B: "CA" is nearly always a certificate authority.
NEVER = set("""
    adapter alpha base baseline beta bound ca claim cluster component consolidation
    context controller fleet hook kind kubectl kubernetes mttr object phase release restricted
    revision rollback schedule scheduling shadow stable tenant transformer usage values watch workload
""".split()) | {"garbage collection"}
# Words with two meanings: what must stand near one, and what must not. "Near" is
# the same paragraph, up to NEAR characters away.
NEAR = 90
SENSE = {word: tuple(re.compile(rule, re.I) if rule else None for rule in rules) for word, rules in {
    "a-b": (r"canary|model|shadow|traffic", ""),
    "attestation": (r"cosign|digest|image|provenance|sbom|sign|slsa", ""),
    "authentication": (r"admission|api ?server|control plane|kubelet|rbac", "registry"),
    "authorization": (r"admission|api ?server|kubelet|rbac|\bverb", "header|oauth"),
    "autoscaling": ("", "autoscaling group"),
    "blast radius": (r"chaos|experiment|fault", ""),
    "checkpointing": (r"gang|preempt|resume|train", "container checkpointing"),
    "control plane": ("", r"\bbgp\b|crossplane|envoy|istio|konnect|kserve|linkerd|mesh"
                          r"|production control plane|second control"),
    "cordon": (r"\bnode|drain", ""),
    "cr": ("", r"\bcvss|\bir\b"),
    "default-deny": ("", r"\b403\b|istio|jwt"),
    "drain": (r"\bnode|budget|cordon|kubectl|pdb", r"connection|prestop|\bray|request|sigkill|traffic"),
    "drift detection": ("", r"evidently|model|population"),
    "eviction": (r"\bpod|\bnode|budget|kubelet|pdb|pressure", "cache|buffer|tier"),
    "flight recorder": (r"execution trace|goroutine|runtime", "nccl|pytorch"),
    "global service": ("", "budget|quota|rate"),
    "impersonation": (r"--as|can-i|rbac|\bverb", "cloud|project"),
    "ingress": ("", r"egress|direction|policy"),
    "job": ("", r"\bdsl\b"),
    "leader election": ("", r"\barp\b|etcd|postgres|primary|quorum|raft|\bvip\b|\bwal\b"),
    "load shedding": ("", r"\bpages\b"),
    "namespace": ("", r"\b(?:cgroup|host|ipc|kernel|linux|mount|net|network|pid|process|time|user|uts) namespace"
                      r"|cgroup|(?:global|provider) namespace|rekor|rule id"),
    "node": ("", r"abac|authorizer|local node|node\.?js|npm|package"
                 r"|\bnode (?:\d|actions|app\b|docs|process|proxy|run\b)|\b(?:java|python|rust)\b"),
    "overlay": (r"base|dev|kustomize|patch|prod|staging",
                r"compliance|filesystem|framework|kernel|\bmss\b|\bmtu\b|network|rootfs|vxlan"),
    "preemption": (r"priorit|schedul", "kueue|queue|quota|request|spot|vllm"),
    "quality gate": (r"canary|model|traffic", "sonar"),
    "reconciliation": ("", "app-level|outbox|policy reconciliation|stripe"),
    "resource limit": ("", "control polic"),
    "resource request": ("", "azure|reject"),
    "scheduler profile": ("", "apiserver"),
    "sse": (r"event|stream|token", "encrypt|kms|s3"),
}.items()}

TOKEN = re.compile(r"""<!--.*?-->|<(pre|script|style|svg)\b.*?</\1>|<(?:"[^"]*"|'[^']*'|[^'">])*>|[^<]+|<""", re.S)
TAG = re.compile(r"<(/?)([a-zA-Z][a-zA-Z0-9]*)")
WORD = re.compile(r"(?<![\w/.\-@#:$=&])[A-Za-z0-9]+")
VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
HEADINGS = {"h1", "h2", "h3", "h4", "h5", "h6"}
SKIP_TAGS = HEADINGS | {"a", "button", "code", "details", "figure", "kbd", "label", "noscript", "pre", "samp",
                        "script", "style", "summary", "svg", "template", "th"}
SKIP_CLASS = re.compile(r'\bclass="[^"]*\b(?:mermaid|admonition-title|md-annotation|footnote|es-added)\b')
# A section that the short view closes, as tools/essentials/view.py writes it.
CLOSED = re.compile(r'<div class="es-body".*?</div><!--es-->', re.S)
INLINE = {"a", "abbr", "b", "code", "del", "em", "i", "mark", "s", "small", "span", "strong", "sub", "sup", "u"}
SENTENCE_START = re.compile(r"""(?:^|[.!?:;|])["'(\s]*$""")
# "the IAM Role", "a Transit Gateway"; but "The Service" is the Service.
NAME_BEFORE = re.compile(r"\b(?!(?:A|An|And|Any|As|At|Both|But|By|Each|Every|For|From|If|In|It|Its|No|Not|On|One"
                         r"|Only|Or|That|The|This|To|Two|When|With|Without|Your)\s)[A-Z][\w-]*\s+$")
NAME_AFTER = re.compile(r"\s+[A-Z][a-z]")                    # "the Secret Manager"
BLOCK_END = re.compile(r"</?(?:p|li|td|tr|ul|ol|div|h[1-6]|pre|table|blockquote)\b")
# "**Taint.** A mark on a node ...": the chapter explains the term itself.
FOLD = re.compile(r"<details\b.*?</details>", re.S)
EXPLAINED = re.compile(r"<(?:p|li|td)>\s*<strong>([^<]{2,60}?)[.:]?</strong>")


@dataclass(frozen=True)
class Form:
    """One way to write a term, tried where its first word stands."""
    entry: glossary.Entry
    first: tuple[str, ...]     # the first word in small letters, with its plurals
    pattern: re.Pattern
    needs: str                 # a word the page must use too: "Cohort (Kueue)" needs Kueue
    everyday: bool
    sense: tuple[re.Pattern | None, re.Pattern | None]


@dataclass(frozen=True)
class Use:
    start: int
    end: int
    section: int
    entry: glossary.Entry
    closed: bool = False       # in a section that the short view closes


def initials(phrase: str) -> str:
    words = re.findall(r"[A-Za-z0-9]+", re.sub(r"([a-z])([A-Z])", r"\1 \2", phrase))
    return "".join(word[0] for word in words).lower()


def writings(headword: str) -> list[tuple[str, str]]:
    """The names in a headword, each with the word it needs beside it.

    "CNI (Container Network Interface)" is two names. "Cohort (Kueue)" is one,
    and Kueue says where it belongs. "Role / ClusterRole" is two.
    """
    main, bracket = headword, ""
    found = re.fullmatch(r"([^()]+) \(([^()]+)\)", headword)
    if found:
        main, bracket = found.groups()
    elif "(" in headword:
        return []
    names, needs = main.split(" / "), ""
    if bracket:
        short, long = sorted((main, bracket), key=len)
        letters = re.sub(r"[^a-z0-9]", "", short.lower())
        if " " not in short and len(letters) > 1 and initials(long).startswith(letters.rstrip("s")[:4]):
            names.append(bracket)
        else:
            needs = bracket.split()[0].strip(",").lower()
    return [(name, needs) for name in names if re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9 .\-]*[A-Za-z0-9])?", name)]


def forms(entry: glossary.Entry) -> list[Form]:
    out = []
    for name, needs in writings(entry.name):
        words, small = name.split(), name.lower()
        single = len(words) == 1
        if small in NEVER or len(name) < 3 and not name.isupper():
            continue
        parts = []
        for word in words:
            # A name with capitals or digits inside is meant as it is written, and
            # so is a single word with a capital, unless it is in SMALL_TOO.
            exact = re.search(r"[A-Z0-9]", word[1:]) or single and word[0].isupper() and small not in SMALL_TOO
            first = word[0] if exact or not word[0].isalpha() else f"[{word[0].lower()}{word[0].upper()}]"
            parts.append(first + re.escape(word[1:]))
        body, end = r"\s+".join(parts), "(?:s|es)?"
        first = re.match(r"[a-z0-9]+", small)[0]
        if re.search(r"[a-z]s$", name):
            end = ""
        elif re.search(r"[b-df-hj-np-tv-xz]y$", name):
            body, end = body[:-1], "(?:y|ies)"
        out.append(Form(
            entry,
            (first, first + "s", first + "es", first[:-1] + "ies") if single else (first,),
            re.compile(body + end + r"(?![\w/\-=]|\.\w|\(\))"),
            needs,
            single and small in EVERYDAY,
            SENSE.get(small, (None, None)),
        ))
    return out


class Book:
    """Appendix B by the first word of each way to write a term."""

    def __init__(self, entries: list[glossary.Entry]) -> None:
        self.forms: dict[str, list[Form]] = collections.defaultdict(list)
        for entry in entries:
            for form in forms(entry):
                for word in form.first:
                    self.forms[word].append(form)

    def at(self, text: str, place: int, word: str) -> tuple[int, list[Form]]:
        """The longest term that starts at `place`: its end, and who defines it."""
        best, found = 0, []
        for form in self.forms.get(word.lower(), ()):
            match = form.pattern.match(text, place)
            if match and match.end() > best:
                best, found = match.end(), [form]
            elif match and match.end() == best:
                found.append(form)
        return best, found


def terms_in(text: str, book: Book) -> set[glossary.Entry]:
    return {form.entry for word in WORD.finditer(text) for form in book.at(text, word.start(), word[0])[1]}


def explained(html: str, book: Book) -> set[glossary.Entry]:
    """The terms that a chapter explains itself, or that are in its title. A
    fold-out does not count: what it says is closed to a reader of the text."""
    html = FOLD.sub("", html)
    title = re.search(r"<h1\b.*?</h1>", html, re.S)
    out = terms_in(re.sub(r"<[^>]+>", " ", title[0]), book) if title else set()
    for bold in EXPLAINED.finditer(html):
        end, found = book.at(bold[1], 0, (WORD.match(bold[1]) or [""])[0])
        if end == len(bold[1]):
            out.update(form.entry for form in found)
    return out


def scan(html: str, path: str, book: Book) -> list[Use]:
    """The first use of each term under each heading of a page, in order."""
    uses, seen = [], set()
    lower, own = html.lower(), explained(html, book)
    skip: list[str] = []                   # the open tags inside a skipped element
    section, quiet, cells = 0, 0, 0
    closed = [found.span() for found in CLOSED.finditer(html)]
    before, heading = "", ""               # the paragraph so far; "2Title" in a heading

    def means(form: Form, said: str, end: int) -> bool:
        """Is this use the thing that Appendix B describes?"""
        rest = html[end:end + 600]
        stop = BLOCK_END.search(rest)
        rest = re.sub(r"<[^>]*>?", "", rest[:stop.start()] if stop else rest)
        if form.everyday and (SENTENCE_START.search(said) or NAME_BEFORE.search(said) or NAME_AFTER.match(rest)):
            return False
        wanted, unwanted = form.sense
        said, rest = (" ".join(re.split(r"\s+", text)) for text in (said[-NEAR:], rest[:NEAR]))
        near, around = said + form.entry.name + rest, said + "\n" + rest
        return not (wanted and not wanted.search(around) or unwanted and unwanted.search(near))

    def look(text: str, offset: int) -> None:
        nonlocal before
        done = 0
        for word in WORD.finditer(text):
            if word.start() < done:
                continue
            end, found = book.at(text, word.start(), word[0])
            if not found:
                continue
            done = end
            form = found[0]
            if (section, form.entry) in seen or form.needs not in lower:
                continue
            if any(one.entry in own or path in (covered for covered, _ in one.entry.covered) for one in found):
                continue
            if means(form, before + text[:word.start()], offset + end):
                seen.add((section, form.entry))
                hidden = any(start <= offset < stop for start, stop in closed)
                uses.append(Use(offset + word.start(), offset + end, section, form.entry, hidden))
        before = (before + text)[-2 * NEAR:]

    for token in TOKEN.finditer(html):
        if token[1]:                       # code, a drawing
            before = ""
            continue
        tag = TAG.match(token[0])
        if not tag:
            if token[0].startswith("<"):
                continue
            if heading:
                heading += token[0]
            elif not skip and not quiet:
                look(token[0], token.start())
            else:
                before += token[0]
            continue
        name, closing = tag[2].lower(), bool(tag[1])
        if name in VOID:
            continue
        if name not in INLINE:
            before = ""
        if closing:
            if heading and name in HEADINGS:
                level, title = int(heading[0]), heading[1:].strip()
                if level <= quiet:
                    quiet = 0
                if not quiet and QUIET.match(title):
                    quiet = level
                section, heading = section + 1, ""
            # A </p> that closes nothing in here ends nothing: Python-Markdown
            # writes a fold-out in a list item as <p><details>...</p>.
            if name in skip:
                while skip.pop() != name:
                    pass
            continue
        if name == "tr":
            cells = 0
        elif name == "td":
            cells += 1
        if skip or name in SKIP_TAGS or name == "td" and cells == 1 or SKIP_CLASS.search(token[0]):
            skip.append(name)
        if name in HEADINGS and len(skip) == 1:
            heading = name[1]
    return uses


def choose(uses: list[Use], chapters_using: dict[glossary.Entry, int]) -> list[Use]:
    """At most PER_SECTION under each heading, and each term once."""
    chosen, marked = [], set()
    by_section: dict[int, list[Use]] = collections.defaultdict(list)
    for use in uses:
        by_section[use.section].append(use)
    for section in sorted(by_section):
        fresh = [use for use in by_section[section] if use.entry not in marked]
        fresh.sort(key=lambda use: (chapters_using[use.entry], use.start))
        for use in fresh[:PER_SECTION]:
            marked.add(use.entry)
            chosen.append(use)
    return sorted(chosen, key=lambda use: use.start)


def again(uses: list[Use], chosen: list[Use]) -> list[Use]:
    """The marks that only the short view shows: each term whose mark is in a
    closed section, at its first use in the text that stays. PER_SECTION does
    not hold these back, so a reader meets the meaning at the first use."""
    lost = {use.entry for use in chosen if use.closed}
    extra = []
    for use in uses:
        if use.entry in lost and not use.closed:
            lost.remove(use.entry)
            extra.append(use)
    return extra


def short(definition: str) -> str:
    """A definition without its list of other places to read, "(Also see ...)"."""
    return re.sub(r"\s*\((?:Also|See also|Introduced|Read) .*\)\.?$", "", definition, flags=re.S)


def mark(html: str, uses: list[Use], root: str, names: dict[str, str], extra: list[Use] = ()) -> str:
    """The page with its terms marked, and their definitions after the text.

    `root` leads from the page to the site's root; `names` gives the title of a
    page by its source path. `extra` are the marks of `again`: essentials.js
    makes each a link while the short view is shown.
    """
    if not uses:
        return html
    book = root + glossary.page_url(glossary.SOURCE)
    out, last, definitions = [], 0, []
    for use in sorted([*uses, *extra], key=lambda use: use.start):
        entry, name = use.entry, "meaning-" + use.entry.anchor[5:]
        opening = (f'<a class="es-meaning" data-href="{book}#{entry.anchor}" data-card="{name}">' if use in extra else
                   f'<a class="meaning" href="{book}#{entry.anchor}" aria-describedby="{name}">')
        out += [html[last:use.start], opening, html[use.start:use.end], "</a>"]
        last = use.end
        if use in extra:
            continue                                  # its card is there already
        places: dict[str, str] = {}
        for path, anchor in entry.covered:
            places.setdefault(path, anchor)
        covered = ", ".join(f'<a href="{root}{glossary.page_url(path, anchor)}">{names[path]}</a>'
                            for path, anchor in places.items())
        definitions.append(
            f'<div class="meaning-card"><p class="meaning-term">{glossary.to_html(entry.term, root)}</p>'
            f'<p id="{name}">{glossary.to_html(short(entry.definition), root)}</p>'
            f'<p class="meaning-more">Covered in {covered}<br>'
            f'<a href="{book}#{entry.anchor}">In the glossary</a></p></div>')
    script = f'<script src="{root}javascripts/meanings.js" defer></script>'
    return "".join(out) + html[last:] + '\n<div id="meanings" hidden>\n' + "\n".join(definitions) + f"\n</div>\n{script}\n"


def anchor_rows(html: str, entries: list[glossary.Entry]) -> str:
    """Appendix B with an id on the row of each term, to link to."""
    rows = re.compile(r"<tr>(?=\s*<td><strong>)")
    if len(rows.findall(html)) != len(entries):
        raise ValueError(f"{len(rows.findall(html))} rows on the page, {len(entries)} in {glossary.SOURCE}")
    ids = iter(entries)
    return rows.sub(lambda _: f'<tr id="{next(ids).anchor}">', html)
