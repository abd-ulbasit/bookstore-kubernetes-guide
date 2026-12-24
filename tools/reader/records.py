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

import glossary
from sections import Section, cut

CHAPTER = re.compile(r"^(\d\d)-[^/]+/(\d\d)-[^/]+\.md$")
NUMBER = re.compile(r"^\d\d(\.\d\d)?\s*[:.,-]?\s+")

# How much a page counts next to a chapter. Example files and runbooks repeat
# the words of the chapters that explain them, so they come last.
CHAPTER_WEIGHT, OTHER_WEIGHT, EXAMPLE_WEIGHT = 1.0, 0.6, 0.2
# Inside a page: the page's title, a heading, text, code.
TITLE, HEADING, PROSE, CODE = 8.0, 6.0, 1.0, 0.4
# Sections that name many things without explaining them.
ASIDE = re.compile(r"^(test your understanding|further reading|cited, not run|footprint)", re.I)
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


def terms_by_page(entries: list[glossary.Entry]) -> dict[str, list[tuple[str, str]]]:
    """{source path: [(term, anchor)]}: what each chapter is the place to read about."""
    out: dict[str, list[tuple[str, str]]] = {}
    for entry in entries:
        for path, anchor in entry.covered:
            out.setdefault(path, []).append((entry.name, anchor))
    return out


def records(path: str, url: str, part: str, sections: list[Section], terms: list[tuple[str, str]]) -> list[dict]:
    """The search records of one page."""
    if HIDDEN.match(path) or not sections:
        return []
    number = number_of(path)
    example = path.startswith("examples/")
    base = CHAPTER_WEIGHT if number else EXAMPLE_WEIGHT if example else OTHER_WEIGHT
    title = plain_title(sections[0].title) or sections[0].title or path
    page = f"{number} {title}" if number else title
    out = []
    for position, section in enumerate(sections):
        if position and not section.anchor:
            continue                                  # nothing to jump to
        weight = base * (ASIDE_WEIGHT if ASIDE.match(section.title) else 1)
        covered = [term for term, anchor in terms if position == 0 or anchor == section.anchor]
        out.append({
            "url": url + (f"#{section.anchor}" if position else ""),
            "part": "Example files" if example else part,
            "page": page,
            "title": section.title if position else title,
            # These three are searched on top of the text: a match counts more.
            "name": "" if example else section.title if position else title,
            "chapter": page if number else "",
            "terms": " · ".join(covered) if number else "",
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
        if record["chapter"]:
            used.update(set(split(record["prose"].lower())))
            named.update(split(f'{record["title"]} {record["terms"]}'.lower()))
    known = [word for word, count in used.most_common() if count >= 4 or word in named]
    return " ".join(known + sorted(named - used.keys()))


def dump(all_records: list[dict]) -> str:
    return json.dumps({"records": all_records, "words": words(all_records)}, ensure_ascii=False)
