"""MkDocs hook for finding things on the site: search.

Search. Material's own index holds the full text of every page in one file,
which a browser fetches on every page. Here the pages stay out of that index,
and their sections go to Pagefind instead (records.py, build-search.mjs).
Material keeps drawing the search box and the results: only its worker is
replaced (full-guide/javascripts/search-worker.js).
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from mkdocs.exceptions import PluginError

import glossary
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

log = logging.getLogger("mkdocs.hooks.reader")


class Build:
    """What one build of the site collects. `mkdocs serve` makes many."""

    def __init__(self, docs: Path) -> None:
        self.entries = glossary.parse((docs / glossary.SOURCE).read_text(encoding="utf-8"))
        self.terms = records.terms_by_page(self.entries)
        self.records: list[dict] = []
        self.search = ""
        self.tag = ""


build: Build


def on_config(config, **_):
    global build
    build = Build(Path(config.docs_dir))


def on_page_content(html, page, **_):
    path = page.file.src_uri
    sections = cut(html)
    if sections and not sections[0].title:
        sections[0].title = page.title
    if page.meta.get("search", {}).get("exclude"):
        return
    part = page.parent.title if page.parent else ""
    build.records += records.records(path, page.url, part, sections, build.terms.get(path, []))
    page.meta["search"] = {**page.meta.get("search", {}), "exclude": True}


def on_env(env, **_):
    build.search = records.dump(build.records)
    build.tag = hashlib.sha256(build.search.encode()).hexdigest()[:10]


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


def on_post_template(output_content, template_name, **_):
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
