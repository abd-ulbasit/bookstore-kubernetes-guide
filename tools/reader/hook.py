"""MkDocs hook for finding things on the site: search, menu and meanings.

Search. Material's own index holds the full text of every page in one file,
which a browser fetches on every page. Here the pages stay out of that index,
and their sections go to Pagefind instead (records.py, build-search.mjs).
Material keeps drawing the search box and the results: only its worker is
replaced (full-guide/javascripts/search-worker.js).

Menu. Which Part is under which tab is in full-guide/.pages. The labels of the
chapters and the order of "Next" are made here.

Not found. The theme's 404 page only says so; it gets links.

Meanings. The first use of a glossary term in a chapter shows its definition
(meanings.py). They are added after the search records are cut, so search finds
a definition once, in Appendix B.
"""

from __future__ import annotations

import collections
import hashlib
import json
import logging
import os
import re
import shutil
import subprocess
import tempfile
from html import escape
from pathlib import Path
from urllib.parse import urlsplit

from mkdocs.exceptions import PluginError
from mkdocs.utils import get_relative_url

import glossary
import meanings
import records
from sections import cut

HERE = Path(__file__).parent
WORKER = "javascripts/search-worker.js"
CONFIG = re.compile(r'(<script id="__config" type="application/json">)(.*?)(</script>)', re.S)
MATERIAL_WORKER = re.compile(r"^(.*?)assets/javascripts/workers/search\.[0-9a-f]+\.min\.js$")
TRANSLATIONS = {
    "search.result.none": "Nothing found. Try fewer words, or another name for it",
    "search.result.one": "1 page",
    "search.result.other": "# pages, best match first",
}

NOT_FOUND = "<h1>404 - Not found</h1>"
PART = re.compile(r"^\d\d-[^/]+/")

log = logging.getLogger("mkdocs.hooks.reader")


class Build:
    """What one build of the site collects. `mkdocs serve` makes many."""

    def __init__(self, docs: Path) -> None:
        self.entries = glossary.parse((docs / glossary.SOURCE).read_text(encoding="utf-8"))
        self.terms = records.terms_by_page(self.entries, records.asked_terms())
        self.records: list[dict] = []
        self.book = meanings.Book(self.entries)
        self.uses: dict[str, tuple[str, list[meanings.Use]]] = {}     # with the text they are in
        self.chapters_using: dict[glossary.Entry, int] = {}
        self.names: dict[str, str] = {}
        self.search = ""
        self.tag = ""


build: Build


def on_config(config, **_):
    global build
    build = Build(Path(config.docs_dir))


def on_nav(nav, **_):
    """Let "Previous" and "Next" follow the numbers, whatever tab a Part is in."""
    def place(page):
        path = page.file.src_uri
        return path.rpartition("/")[0], not path.endswith("/README.md"), path

    parts = sorted((page for page in nav.pages if PART.match(page.file.src_uri)), key=place)
    about = [page for page in nav.pages if "/" not in page.file.src_uri]
    rest = [page for page in nav.pages if page not in parts and page not in about]
    order = about + parts + rest
    for before, page, after in zip([None] + order, order, order[1:] + [None]):
        page.previous_page, page.next_page = before, after


def label(number: str, title: str) -> str:
    """A chapter in the menu: "02.07 The Service data path". A long title ends at
    its first colon; the page itself shows all of it."""
    head, colon, _ = title.partition(": ")
    return f"{number} {head if colon and len(title) > 45 and len(head) > 5 else title}"


def on_page_content(html, page, **_):
    path = page.file.src_uri
    html = html.replace("<th>#</th>", '<th class="count">#</th>')       # reader.css keeps it narrow
    sections = cut(html)
    if sections and not sections[0].title:
        sections[0].title = page.title
    number = records.number_of(path)
    if number and sections:
        title = escape(records.plain_title(sections[0].title), quote=False)
        page.meta["title"] = f"{number} {title}"      # the browser's tab
        page.title = label(number, title)
        build.uses[path] = html, meanings.scan(html, path, build.book)
    build.names[path] = page.meta.get("title") or escape(str(page.title), quote=False)
    if path == "README.md":
        page.meta["hide"] = ["navigation"]            # the page is the menu

    if page.meta.get("search", {}).get("exclude"):
        return html
    part = page.parent.title if page.parent else ""
    build.records += records.records(path, page.url, part, sections, build.terms.get(path, []))
    page.meta["search"] = {**page.meta.get("search", {}), "exclude": True}
    return html


def on_env(env, **_):
    build.search = records.dump(build.records)
    build.tag = hashlib.sha256(build.search.encode()).hexdigest()[:10]
    build.chapters_using = collections.Counter(
        entry for _, uses in build.uses.values() for entry in {use.entry for use in uses})


def on_page_context(context, page, **_):
    path = page.file.src_uri
    if path in build.uses:
        html, uses = build.uses[path]
        if html != page.content:                      # another hook changed the page since
            uses = meanings.scan(page.content, path, build.book)
        chosen = meanings.choose(uses, build.chapters_using)
        root = get_relative_url("", page.url).rstrip("/") + "/"
        page.content = meanings.mark(page.content, chosen, root, build.names, meanings.again(uses, chosen))
    elif path == glossary.SOURCE:
        page.content = meanings.anchor_rows(page.content, build.entries)
    return context


def use_worker(output: str, where: str) -> str:
    """Point Material's settings, written into every page, at our worker."""
    settings = CONFIG.search(output)
    if not settings:
        return output
    values = json.loads(settings[2])
    worker = MATERIAL_WORKER.match(values["search"])
    if not worker:
        raise PluginError(f"{where}: Material names its search worker in a new way: {values['search']}")
    values["search"] = f"{worker[1]}{WORKER}?{build.tag}"
    values["translations"].update(TRANSLATIONS)
    text = json.dumps(values)
    for sign in "<>&'":
        text = text.replace(sign, f"\\u{ord(sign):04x}")
    return output[:settings.start(2)] + text + output[settings.end(2):]


def on_post_page(output, page, **_):
    return use_worker(output, page.file.src_uri)


def ways_on(output: str, site_url: str) -> str:
    """Give the "not found" page somewhere to go. It can stand at any address,
    so its links start at the root of the site."""
    if NOT_FOUND not in output:
        raise PluginError("404.html: Material writes its heading in a new way")
    root = urlsplit(site_url or "/").path.rstrip("/") + "/"
    return output.replace(NOT_FOUND, NOT_FOUND + (
        f'\n<p>Go to the <a href="{root}">start page</a> or the '
        f'<a href="{root}contents/">table of contents</a>, or press <kbd>/</kbd> to search.</p>'))


def on_post_template(output_content, template_name, config, **_):
    if template_name == "404.html":
        output_content = ways_on(output_content, config.site_url)
    return use_worker(output_content, template_name)


def on_post_build(config, **_):
    node = os.environ.get("NODE") or shutil.which("node")
    if not node or not (HERE / "node_modules" / "pagefind").is_dir():
        log.info("No search index: it needs Node and `make site-search`. The rest of the site is complete.")
        return
    out = Path(config.site_dir) / "pagefind"
    if out.exists():
        shutil.rmtree(out)
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "records.json"
        source.write_text(build.search, encoding="utf-8")
        run = subprocess.run([node, str(HERE / "build-search.mjs"), str(source), str(out)],
                             capture_output=True, text=True, check=False)
    if run.returncode:
        raise PluginError(f"the search index was not built:\n{run.stderr or run.stdout}")
    log.info(run.stdout.strip())
