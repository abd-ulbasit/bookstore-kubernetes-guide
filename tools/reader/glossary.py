"""Read Appendix B, the only source of the guide's definitions.

Each row of its tables is `| **Term (Alias)** | Definition | [covered in](link) |`.
The search index uses which chapter covers which term; meanings.py shows the
definitions in the text.
"""

from __future__ import annotations

import html
import posixpath
import re
from dataclasses import dataclass

SOURCE = "appendix/B-glossary.md"
ROW = re.compile(r"^\| \*\*([^|]+?)\*\* \| (.+) \| ([^|]+) \|$")
LINK = re.compile(r"\[([^\]]+)\]\(([^)\s]+)\)")


@dataclass(frozen=True)
class Entry:
    term: str                             # as written, with its aliases and backticks
    definition: str                       # Markdown
    covered: tuple[tuple[str, str], ...]  # ((page source path, anchor), ...)
    anchor: str                           # id of its row in the rendered appendix

    @property
    def name(self) -> str:
        return self.term.replace("`", "")


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def source_path(link: str) -> tuple[str, str]:
    """A link in Appendix B as (path below full-guide/, anchor)."""
    path, _, anchor = link.partition("#")
    return posixpath.normpath(posixpath.join(posixpath.dirname(SOURCE), path)) if path else SOURCE, anchor


def page_url(path: str, anchor: str = "") -> str:
    """The address of a source file, relative to the site's root."""
    base = path[:-3]
    if posixpath.basename(base) in ("README", "index"):
        base = posixpath.dirname(base)
    return (base + "/" if base else "") + (f"#{anchor}" if anchor else "")


def parse(markdown: str) -> list[Entry]:
    """Every entry, in order. A row in another shape is an error, not a gap."""
    entries, seen = [], {}
    for number, line in enumerate(markdown.splitlines(), 1):
        if not line.startswith("|") or line.startswith("|---") or line.startswith("| Term |"):
            continue
        row = ROW.match(line)
        if not row:
            raise ValueError(f"{SOURCE}:{number}: expected `| **Term** | definition | [chapter](link) |`")
        term, definition, covered = (cell.strip() for cell in row.groups())
        anchor = "term-" + slug(term)
        seen[anchor] = seen.get(anchor, 0) + 1
        if seen[anchor] > 1:
            anchor += f"-{seen[anchor]}"
        entries.append(Entry(term, definition, tuple(source_path(url) for _, url in LINK.findall(covered)), anchor))
    return entries


def to_html(markdown: str, root: str) -> str:
    """The small Markdown of a definition (code, bold, italics, links) as HTML."""
    parts = re.split(r"(`[^`]+`|\[[^\]]+\]\([^)\s]+\))", markdown)
    out = []
    for part in parts:
        link = LINK.fullmatch(part)
        if part.startswith("`") and part.endswith("`") and len(part) > 2:
            out.append(f"<code>{html.escape(part[1:-1])}</code>")
        elif link:
            url = link[2] if "://" in link[2] else root + page_url(*source_path(link[2]))
            out.append(f'<a href="{html.escape(url)}">{html.escape(link[1].replace("`", ""))}</a>')
        else:
            text = html.escape(part, quote=False)
            text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
            out.append(re.sub(r"(?<![*\w])\*([^*\s][^*]*)\*(?![*\w])", r"<em>\1</em>", text))
    return "".join(out)
