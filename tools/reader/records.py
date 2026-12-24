"""Turn the site's pages into search records, one per section.

A record is what one search result can point at: a heading, the text under it
and where it sits in the guide. build-search.mjs hands the records to Pagefind,
which writes the index in small pieces that a browser loads when they are asked
for. How it was chosen and measured: docs/adr/0013.
"""

from __future__ import annotations

import collections
import json
import re
from pathlib import Path

import glossary
import meanings
from sections import Section, cut

CHAPTER = re.compile(r"^(\d\d)-[^/]+/(\d\d)-[^/]+\.md$")
NUMBER = re.compile(r"^\d\d(\.\d\d)?\s*[:.,-]?\s+")

# How much a page counts next to a chapter. Example files and runbooks repeat
# the words of the chapters that explain them, so they come last. The start page
# and the table of contents only name the chapters.
CHAPTER_WEIGHT, OTHER_WEIGHT, LIST_WEIGHT, EXAMPLE_WEIGHT = 1.0, 0.6, 0.3, 0.2
ABOUT = {"how-to-use.md", "the-bookstore.md", "about.md"}        # these count like a chapter
LISTS = {"README.md", "contents.md"}
# Inside a page: the page's title, a heading, text, code.
TITLE, HEADING, PROSE, CODE = 8.0, 6.0, 1.0, 0.4
# Sections, with all below them, that name many things without explaining them.
# So do the drills of Appendix G: a scenario gives a symptom, and its chapter is
# what a reader with that symptom needs.
ASIDE = re.compile(r"^(test your understanding|further reading|cited, not run|footprint|lab header"
                   r"|the scenarios|public postmortems|design reviews)\b", re.I)
ASIDE_WEIGHT = 0.3

# Never in the index, not even its titles: the planted faults of a review
# exercise, whose answers the reader has to find.
HIDDEN = re.compile(r"^examples/services/unfamiliar/")


def number_of(path: str) -> str | None:
    """"02.07" for a chapter's source path, None for any other page."""
    chapter = CHAPTER.match(path)
    return f"{chapter[1]}.{chapter[2]}" if chapter else None


def plain_title(title: str) -> str:
    """A chapter's title without the number it is written with."""
    return NUMBER.sub("", title)


def names(entry: glossary.Entry) -> str:
    """The term with its other names, as search-worker.js reads them:
    "CNI / Container Network Interface", "Cohort (Kueue)"."""
    ways = meanings.writings(entry.name)
    if not ways or ways[0][1]:
        return entry.name
    return " / ".join(name for name, _ in ways)


def terms_by_page(entries: list[glossary.Entry], asked: dict[str, list[str]]) -> dict[str, list[tuple[str, str]]]:
    """{source path: [(term, anchor)]}: what each page is the place to read about,
    from Appendix B and from search-terms.json."""
    out: dict[str, list[tuple[str, str]]] = {}
    for entry in entries:
        for path, anchor in entry.covered:
            out.setdefault(path, []).append((names(entry), anchor))
    for place, terms in asked.items():
        path, _, anchor = place.partition("#")
        out.setdefault(path, []).extend((term, anchor) for term in terms)
    return out


def asked_terms() -> dict[str, list[str]]:
    return json.loads(Path(__file__).with_name("search-terms.json").read_text(encoding="utf-8"))["terms"]


def records(path: str, url: str, part: str, sections: list[Section], terms: list[tuple[str, str]]) -> list[dict]:
    """The search records of one page."""
    if HIDDEN.match(path) or not sections:
        return []
    number = number_of(path)
    example = path.startswith("examples/")
    base = (CHAPTER_WEIGHT if number or path in ABOUT else EXAMPLE_WEIGHT if example
            else LIST_WEIGHT if path in LISTS else OTHER_WEIGHT)
    title = plain_title(sections[0].title) or sections[0].title or path
    page = f"{number} {title}" if number else title
    out, aside = [], 0
    for position, section in enumerate(sections):
        if position and section.level <= aside:
            aside = 0
        if position and not aside and ASIDE.match(section.title):
            aside = section.level
        if position and not section.anchor:
            continue                                  # nothing to jump to
        weight = base * (ASIDE_WEIGHT if aside else 1)
        covered = [term for term, anchor in terms if position == 0 or anchor == section.anchor]
        out.append({
            "url": url + (f"#{section.anchor}" if position else ""),
            "part": "Example files" if example else part,
            "page": page,
            "title": section.title if position else title,
            # These three are searched on top of the text: a match counts more.
            "name": "" if example else section.title if position else title,
            "chapter": page if number or path in ABOUT else "",
            "terms": " · ".join(covered),
            "prose": section.prose,
            "code": section.code,
            "weights": [(HEADING if position else TITLE) * weight, PROSE * weight, CODE * weight],
        })
    return out


def words(all_records: list[dict]) -> str:
    """The words of the chapters, most used first: for spelling and completion."""
    used, named = collections.Counter(), set()
    split = re.compile(r"[a-z][a-z0-9]{2,}").findall
    for record in all_records:
        if record["chapter"] or record["terms"]:
            used.update(set(split(record["prose"].lower())))
            named.update(split(f'{record["title"]} {record["terms"]}'.lower()))
    known = [word for word, count in used.most_common() if count >= 4 or word in named]
    return " ".join(known + sorted(named - used.keys()))


def dump(all_records: list[dict]) -> str:
    return json.dumps({"records": all_records, "words": words(all_records)}, ensure_ascii=False)
