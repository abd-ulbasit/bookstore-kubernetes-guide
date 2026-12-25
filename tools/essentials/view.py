"""The short view of a chapter: where its sections are and what to add to them.

The input is the HTML that MkDocs renders from one chapter, and the chapter's
entry in data/NN.json. Nothing is removed from the page. A closed section is
wrapped in a <div>, a long block gets a class and a button, and the rest is the
switch, the notes and the small marks. Without JavaScript all of it is hidden
and the page reads as before (essentials.css). Why: docs/adr/0014.

Standard library only.
"""

from __future__ import annotations

import html as entities
import math
import posixpath
import re
from dataclasses import dataclass
from urllib.parse import unquote, urljoin, urlsplit

SAVES = 0.10                     # the switch appears only if this much of the page closes
SHOWN = {"command": 14, "other": 10}   # lines of a long block in the short view
SLACK = 4                        # a block this little over the limit stays whole
# A fence in the Markdown with one of these languages holds commands. The page
# does not say which language a block had, so blocks are matched by their text.
SHELL_FENCE = re.compile(r"^([ \t>]*)(`{3,}|~{3,})[ \t]*\{?[ \t]*\.?(?:bash|console|powershell|sh|shell|shell-session|zsh)\b"
                         r"[^\n]*\n(.*?)^[ \t>]*\2", re.M | re.S)

# The ending of a heading that names how its drawing was written. The site
# shows drawings, so it drops the ending; anchors are made from the full title.
DRAWN = r"\s*\((?:Mermaid|ASCII)(?:,? sequence)?\)"
DRAWN_IN_HEADING = re.compile(DRAWN + r'(?=(?:</(?:code|em|strong)>)?<a class="headerlink")')
DRAWN_IN_TITLE = re.compile(DRAWN + r"$")

SELF_TEST = re.compile(r"^test your understanding", re.I)
# The comment tells tools/reader/meanings.py where a closed section ends.
CLOSING = "</div><!--es-->"

# Comments and whole <pre>, <script>, <style> and <svg> elements are one token.
# A "<" before anything but a name is text, as in a browser: an answer in
# <details> may hold "< 500ms", and Markdown leaves it as it is.
TOKEN = re.compile(r"""<!--.*?-->|<(pre|script|style|svg)\b(?:"[^"]*"|'[^']*'|[^'">])*>.*?</\1>"""
                   r"""|</?[a-zA-Z](?:"[^"]*"|'[^']*'|[^'">])*>|[^<]+|<""", re.S)
TAG = re.compile(r"<(/?)([a-zA-Z][a-zA-Z0-9]*)")
ATTRIBUTE = re.compile(r"""\s([\w:-]+)(?:=(?:"([^"]*)"|'([^']*)'))?""")
VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
HEADINGS = {"h1", "h2", "h3", "h4", "h5", "h6"}
# A heading inside one of these is not a section of the page. (A <p> or an
# inline element ends where the browser says, so they do not count.)
BOXES = {"article", "aside", "blockquote", "details", "div", "dl", "figure", "li", "ol", "section", "table", "td", "ul"}
BLOCKS = HEADINGS | {"blockquote", "div", "li", "ol", "p", "summary", "table", "tr", "ul"}


def attributes(tag: str) -> dict[str, str]:
    inside = re.sub(r"^<[\w-]+|/?>$", "", tag)
    return {name: entities.unescape(a or b) for name, a, b in ATTRIBUTE.findall(inside)}


def plain(fragment: str) -> str:
    """The text of some HTML."""
    return entities.unescape(re.sub(r"<[^>]*>", "", fragment))


@dataclass
class Heading:
    level: int
    id: str
    start: int               # where its "<hN" is
    end: int                 # just after its "</hN>"
    top: bool                # not inside a quote, a list, a box or a tab
    inner: str = ""          # its HTML, without the permalink

    @property
    def title(self) -> str:
        return " ".join(plain(self.inner).split())


def outline(html: str) -> tuple[list[Heading], int]:
    """The headings of a page in order, and where its text ends (the footnotes
    are not part of the last section)."""
    found: list[Heading] = []
    open_tags: list[str] = []
    end = len(html)
    current = None
    for token in TOKEN.finditer(html):
        tag = not token[1] and TAG.match(token[0])
        if not tag:
            continue
        name = tag[2].lower()
        if tag[1]:
            if name in open_tags:
                while open_tags.pop() != name:
                    pass
            if current and name == f"h{current.level}":
                inner = html[html.index(">", current.start) + 1:token.start()]
                current.inner = re.sub(r'<a class="headerlink".*?</a>', "", inner, flags=re.S)
                current.end = token.end()
                current = None
            continue
        if name in HEADINGS:
            current = Heading(int(name[1]), attributes(token[0]).get("id", ""), token.start(), token.end(),
                              not open_tags)
            found.append(current)
        elif name == "div" and not open_tags and "footnote" in attributes(token[0]).get("class", "").split():
            end = min(end, token.start())
        if name in BOXES:
            open_tags.append(name)
    return found, end


def regions(headings: list[Heading], end: int, folds: set[str]) -> list[tuple[Heading, int]]:
    """Each folded heading with the place where its section ends: the next
    heading of the same or a higher level, or the end of the text."""
    out = []
    for position, heading in enumerate(headings):
        if heading.id not in folds:
            continue
        after = next((other.start for other in headings[position + 1:]
                      if other.top and other.level <= heading.level), max(end, heading.end))
        out.append((heading, after))
    return out


@dataclass
class Block:
    """A code block: where its <div> opens and closes, and how long it is."""
    start: int
    tag: str
    close: int
    lines: int
    show: int                # lines shown in the short view; all of them if not long

    @property
    def long(self) -> bool:
        return self.show < self.lines


def squashed(text: str) -> str:
    return "".join(text.split())


def commands(markdown: str) -> set[str]:
    """The text of each block of commands in a chapter, without its spaces."""
    out = set()
    for quote, _, body in SHELL_FENCE.findall(markdown):
        if ">" in quote:
            body = re.sub(r"(?m)^[ \t]*(?:> ?)+", "", body)
        out.add(squashed(body))
    return out


def code_blocks(html: str, shell: set[str]) -> list[Block]:
    """The code blocks of a page; `shell` is what `commands` found."""
    out = []
    for found in re.finditer(r'(<div class="highlight[^"]*">)(.*?</pre>)\s*(?=</div>)', html, re.S):
        text = plain(re.search(r"<pre\b.*</pre>", found[2], re.S)[0]).rstrip("\n")
        lines = text.count("\n") + 1
        limit = SHOWN["command" if squashed(text) in shell else "other"]
        out.append(Block(found.start(), found[1], found.end(), lines, limit if lines > limit + SLACK else lines))
    return out


@dataclass
class Size:
    words: int = 0
    short_words: int = 0
    height: float = 0.0      # a rough height in pixels at 1440 px wide
    short_height: float = 0.0

    @property
    def share(self) -> float:
        """The share of the words that the short view shows."""
        return self.short_words / self.words if self.words else 1.0

    @property
    def saves(self) -> float:
        return 1 - self.short_height / self.height if self.height else 0.0


def measure(html: str, closed: list[tuple[int, int]], shell: set[str] = frozenset()) -> Size:
    """How much there is to read, and how much the short view leaves of it.

    What a reader has to open first (<details>) is not counted. The height is an
    estimate, good enough to say whether closing sections shortens the page."""
    size = Size()
    long_blocks = {one.start: one for one in code_blocks(html, shell)}
    details, limit, chars, chars_at = 0, None, 0, 0

    def add(height: float, words: int, place: int, short_height=None, short_words=None) -> None:
        size.height += height
        size.words += words
        if not any(start <= place < end for start, end in closed):
            size.short_height += height if short_height is None else short_height
            size.short_words += words if short_words is None else short_words

    def paragraph() -> None:
        nonlocal chars
        if chars:
            add(math.ceil(chars / 100) * 27 + 12, 0, chars_at)
            chars = 0

    for token in TOKEN.finditer(html):
        kind = token[1]
        if kind == "pre":
            paragraph()
            if not details:
                text = plain(token[0]).rstrip("\n")
                lines = text.split("\n")
                show = limit.show if limit and limit.long else len(lines)
                add(len(lines) * 19 + 40, len(text.split()), token.start(),
                    show * 19 + (70 if show < len(lines) else 40), len(" ".join(lines[:show]).split()))
            continue
        if kind == "svg":
            box = re.search(r'viewBox="[\d.-]+ [\d.-]+ ([\d.]+) ([\d.]+)"', token[0])
            if box and not details and float(box[1]) > 60:        # a drawing, not an icon
                add(float(box[2]) * min(1.0, 920 / float(box[1])) + 50, 0, token.start())
            continue
        if kind or token[0].startswith("<!"):
            continue
        tag = TAG.match(token[0])
        if not tag:
            if not details and token[0] != "&para;":
                words = len(entities.unescape(token[0]).split())
                if words:
                    chars_at = chars_at if chars else token.start()
                    chars += len(token[0])
                    add(0, words, token.start())
            continue
        name, closing = tag[2].lower(), bool(tag[1])
        if name in BLOCKS:
            paragraph()
        if name == "details":
            details += -1 if closing else 1
            if not closing and details == 1:
                add(40, 0, token.start())
        elif name == "div" and not closing:
            limit = long_blocks.get(token.start(), limit)
        elif name in HEADINGS and not closing and not details:
            add(30, 0, token.start())
    paragraph()
    return size


def rounded(minutes: float, full: int) -> int:
    """To the nearest 5 minutes, at least 5 and never more than the full figure."""
    return min(full, max(5, 5 * int(minutes / 5 + 0.5)))


def switch(closed: int, minutes: int | None, share: float) -> str:
    full = short = ""
    if minutes:
        full = f'<span class="es-sr">,</span> <span class="es-time">about {minutes} min to read</span>'
        kept = rounded(minutes * share, minutes)
        # Two equal figures would read as if nothing were saved.
        word = "a little under" if kept == minutes and share < 0.97 else "about"
        short = f'<span class="es-sr">,</span> <span class="es-time">{word} {kept} min</span>'
    line = ("1 section is closed. Its title opens it." if closed == 1 else
            f"{closed} sections are closed. Their titles open them.")
    return (
        # Runs before the text below is painted, so nothing jumps.
        "\n<script>(function(c){c.add('es-js');try{localStorage.getItem('guide-view')==='essentials'"
        "&&c.add('es-short')}catch(e){}})(document.documentElement.classList)</script>\n"
        '<div class="es-switch es-added" role="group" aria-label="How much of this chapter to show">'
        f'<button type="button" data-es-view="full" aria-pressed="true"><span class="es-name">Full</span>{full}</button>'
        f'<button type="button" data-es-view="essentials" aria-pressed="false">'
        f'<span class="es-name">Essentials</span>{short}</button></div>\n'
        f'<p class="es-line es-only es-added">{line}</p>')


def sentence(text: str) -> str:
    """A note of data/NN.json: plain text, with `code` in backticks."""
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", entities.escape(text, quote=False))


def self_test_line(tests: list[dict], titles: dict[str, str]) -> str:
    """"Closed here: questions 5 and 6 need A and B; question 8 needs C." """
    parts = []
    for test in tests:
        questions = test["questions"].strip()
        several = bool(re.search(r",|\band\b|\bto\b|-", questions))
        links = [f'<a href="#{entities.escape(need)}">{titles[need]}</a>' for need in test["needs"]]
        named = " and ".join([", ".join(links[:-1]), links[-1]] if len(links) > 1 else links)
        parts.append(f'{"questions" if several else "question"} {entities.escape(questions)} '
                     f'{"need" if several else "needs"} {named}')
    return f'<p class="es-selftest es-only es-added">Closed here: {"; ".join(parts)}.</p>'


def leads_to(href: str, page_url: str) -> str:
    """The id that a link on this page points at, or "" if it leads elsewhere."""
    parts = urlsplit(href)
    if parts.scheme or parts.netloc or parts.query or not parts.fragment:
        return ""
    here = posixpath.join("/", page_url)
    if parts.path and urlsplit(urljoin("http://page" + here, parts.path)).path != here:
        return ""
    return unquote(parts.fragment)


def numbering(html: str, markdown: str, test: Heading, until: int) -> list[tuple[int, int, str]]:
    """The questions of a self-test as the Markdown numbers them. An answer
    between two questions ends the list, and the next one starts at 1 again, so
    the line that names "question 7" would name nothing. Only the short view
    counts on (essentials.css). Nothing changes if the two do not line up."""
    section = re.search(r"(?mi)^#{2,4}[ \t]+test your understanding[^\n]*$((?s:.*?))(?=^#{1,2}[ \t]|\Z)", markdown, re.S)
    if not section:
        return []
    written = [int(number) for number in
               re.findall(r"(?m)^(\d+)\. ", re.sub(r"(?ms)^(`{3,}|~{3,}).*?^\1", "", section[1]))]
    lists: list[list] = []                       # [where "<ol" ends, its start, its items]
    open_tags: list[str] = []
    for token in TOKEN.finditer(html, test.end, until):
        tag = not token[1] and TAG.match(token[0])
        if not tag or tag[2].lower() not in BOXES:
            continue
        name = tag[2].lower()
        if tag[1]:
            if name in open_tags:
                while open_tags.pop() != name:
                    pass
            continue
        if name == "ol" and not open_tags:
            lists.append([token.start() + 3, int(attributes(token[0]).get("start", 1)), 0])
        elif name == "li" and open_tags == ["ol"]:
            lists[-1][2] += 1
        open_tags.append(name)
    if sum(items for _, _, items in lists) != len(written):
        return []
    edits, first = [], 0
    for place, start, items in lists:
        if items and written[first] != start:
            edits.append((place, place, f' data-es-from="{written[first]}" style="--es-from:{written[first] - 1}"'))
        first += items
    return edits


def build(html: str, entry: dict, markdown: str, minutes: int | None, page_url: str, script: str) -> str:
    """The page with its short view. It comes back unchanged when the short view
    would save less than SAVES of it: such a chapter has no switch."""
    headings, end = outline(html)
    folded = regions(headings, end, {fold["id"] for fold in entry["fold"]})
    if not folded:
        return html
    closed = [(heading.end, after) for heading, after in folded]
    shell = commands(markdown)
    size = measure(html, closed, shell)
    if size.saves < SAVES:
        return html

    def inside(place: int) -> bool:
        return any(start <= place < after for start, after in closed)

    titles = {heading.id: heading.inner for heading in headings}
    folds = {heading.id: after for heading, after in folded}
    hidden = set(folds)
    for start, after in closed:
        hidden.update(entities.unescape(found) for found in re.findall(r'\sid="([^"]+)"', html[start:after]))

    edits: list[tuple[int, int, str]] = []           # (from, to, what stands there instead)

    title = next((heading for heading in headings if heading.level == 1), None)
    place = title.end if title else 0
    edits.append((place, place, switch(len(folded), minutes, size.share)))

    notes: dict[str, str] = {}
    tests = entry.get("self_test", [])
    test_heading = next((heading for heading in headings if SELF_TEST.match(heading.title)), None)
    if tests and test_heading:
        notes[test_heading.id] = "\n" + self_test_line(tests, titles)
        edits += numbering(html, markdown, test_heading, regions(headings, end, {test_heading.id})[0][1])
    for note in entry.get("notes", []):
        notes[note["at"]] = notes.get(note["at"], "") + f'\n<p class="es-note es-only es-added">{sentence(note["text"])}</p>'

    for heading in headings:
        after = notes.get(heading.id, "")
        if heading.id in folds:
            tag = html[heading.start:html.index(">", heading.start) + 1]
            marked = (tag.replace('class="', 'class="es-fold ', 1) if 'class="' in tag
                      else tag[:-1] + ' class="es-fold">')
            edits.append((heading.start, heading.start + len(tag), marked))
            opening = f'\n<div class="es-body" data-es="{entities.escape(heading.id)}">'
            if folds[heading.id] > heading.end:
                edits.append((heading.end, heading.end, after + opening))
                edits.append((folds[heading.id], folds[heading.id], CLOSING + "\n"))
            else:
                edits.append((heading.end, heading.end, after + opening + CLOSING))
        elif after:
            edits.append((heading.end, heading.end, after))

    # A link in the kept text that leads into a closed section says so.
    for link in re.finditer(r"(<a\s[^>]*>)(.*?)</a>", html, re.S):
        tag = attributes(link[1])
        if inside(link.start()) or {"headerlink", "footnote-backref"} & set(tag.get("class", "").split()):
            continue
        if leads_to(tag.get("href", ""), page_url) not in hidden:
            continue
        opened = (link[1].replace('class="', 'class="es-to ', 1) if ' class="' in link[1]
                  else link[1][:-1] + ' class="es-to">')
        edits.append((link.start(1), link.end(1), opened))
        edits.append((link.end(2), link.end(2),
                      '<span class="es-mark es-added" title="Closed in this view">'
                      '<span class="es-sr"> (closed here)</span></span>'))

    for one in code_blocks(html, shell):
        if not one.long:
            continue
        marked = one.tag[:-2] + f' es-long" style="--es-lines:{one.show}">'
        edits.append((one.start, one.start + len(one.tag), marked))
        edits.append((one.close, one.close,
                      f'<button type="button" class="es-more es-added">Show all {one.lines} lines</button>'))

    out, last = [], 0
    for start, stop, text in sorted(edits, key=lambda edit: (edit[0], edit[1])):
        out += [html[last:start], text]
        last = stop
    out.append(html[last:])
    return ("".join(out) + f'\n<script src="{script}" defer onerror="document.documentElement.classList'
            f".remove('es-js','es-short')\"></script>\n")
