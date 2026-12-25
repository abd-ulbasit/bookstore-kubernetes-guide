"""Cut a rendered page into sections: a heading, its anchor, its prose, its code.

Used by the search index and by the glossary (which needs to know what a chapter
says where). Standard library only; the input is the HTML that MkDocs renders
from one Markdown page.

Left out on purpose:
  - everything inside <details>: the guide puts answers there, and a search
    result must not show what the reader has to open;
  - diagrams, scripts and permalinks, which are not text a reader searches for.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from html.parser import HTMLParser

HEADINGS = {"h1", "h2", "h3", "h4", "h5", "h6"}
VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
SKIP_TAGS = {"details", "script", "style", "svg", "noscript", "template"}
SKIP_CLASSES = {"mermaid", "headerlink", "linenos", "md-annotation"}
# A word may not run into the next one where a block ends.
BLOCKS = HEADINGS | {"p", "li", "td", "th", "tr", "div", "pre", "blockquote", "br", "dt", "dd", "table", "ul", "ol"}


@dataclass
class Section:
    title: str = ""
    anchor: str = ""
    level: int = 1
    prose: str = ""
    code: str = ""
    _title: list = field(default_factory=list, repr=False)
    _prose: list = field(default_factory=list, repr=False)
    _code: list = field(default_factory=list, repr=False)


def squeeze(parts: list[str]) -> str:
    return re.sub(r"\s+", " ", "".join(parts)).strip()


class _Cutter(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.sections = [Section()]
        self.skip: list[str] = []      # open tags inside a skipped element
        self.heading: str | None = None
        self.pre = 0

    def handle_starttag(self, tag, attrs):
        if tag in VOID:
            if tag == "br" and not self.skip:
                self._add(" ")
            return
        attrs = dict(attrs)
        classes = set((attrs.get("class") or "").split())
        if self.skip:
            self.skip.append(tag)
            return
        if tag in SKIP_TAGS or classes & SKIP_CLASSES or "data-search-exclude" in attrs:
            self.skip.append(tag)
            return
        if tag in HEADINGS:
            self.sections.append(Section(anchor=attrs.get("id") or "", level=int(tag[1])))
            self.heading = tag
        elif tag == "pre":
            self.pre += 1
        if tag in BLOCKS:
            self._add(" ")

    def handle_endtag(self, tag):
        if tag in VOID:
            return
        if self.skip:
            # Tolerates an unclosed tag inside the skipped element. A </p> that
            # closes nothing in there ends nothing: Python-Markdown writes a
            # fold-out in a list item as <p><details>...</p>.
            if tag in self.skip:
                while self.skip.pop() != tag:
                    pass
            return
        if tag == self.heading:
            self.heading = None
        elif tag == "pre":
            self.pre = max(0, self.pre - 1)
        if tag in BLOCKS:
            self._add(" ")

    def handle_data(self, data):
        if not self.skip:
            self._add(data)

    def _add(self, text):
        section = self.sections[-1]
        (section._title if self.heading else section._code if self.pre else section._prose).append(text)


def cut(html: str) -> list[Section]:
    """The sections of one page, in order. The first has the page's title."""
    cutter = _Cutter()
    cutter.feed(html)
    cutter.close()
    out = []
    for section in cutter.sections:
        section.title = squeeze(section._title)
        section.prose = squeeze(section._prose)
        section.code = squeeze(section._code)
        if section.title or section.prose or section.code:
            out.append(section)
    return out
