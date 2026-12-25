"""MkDocs hook: a chapter's short view, "Essentials" (docs/adr/0014).

Which sections close is in data/NN.json, one file per Part. view.py adds the
switch and the closed sections to a chapter's page, and check.py holds the
rules that the data must keep; a broken one fails the build. The hook also
drops "(Mermaid)" and "(ASCII)" from the end of shown headings.

It is listed after tools/reader/hook.py in mkdocs.yml. Its two steps on a page
have priorities: headings are renamed before the search records are cut, and
the short view is added after, so that search never reads the switch.
"""

from __future__ import annotations

import sys
from pathlib import Path

from mkdocs.exceptions import PluginError
from mkdocs.plugins import CombinedEvent, event_priority
from mkdocs.utils import get_relative_url

sys.path.append(str(Path(__file__).resolve().parents[1] / "reader"))

import check
import hours            # tools/reader
import view

SCRIPT = "javascripts/essentials.js"

entries: dict[str, tuple[str, dict]] = {}
problems: list[str] = []


def on_config(config, **_):
    global entries, problems
    entries, problems = check.load()


def on_files(files, config, **_):
    problems.extend(check.coverage(entries, sorted(f.src_uri for f in files if check.CHAPTER.match(f.src_uri))))


def rename(items) -> None:
    for item in items:
        item.title = view.DRAWN_IN_TITLE.sub("", item.title)
        rename(item.children)


@event_priority(50)
def before_search(html, page, **_):
    rename(page.toc.items)
    return view.DRAWN_IN_HEADING.sub("", html)


@event_priority(-50)
def short_view(html, page, **_):
    path = page.file.src_uri
    if path not in entries:
        return html
    where, entry = entries[path]
    found = check.entry_problems(where, path, entry, html)
    if found:
        problems.extend(found)
        return html
    return view.build(html, entry, page.markdown, hours.reading(page.markdown), page.url,
                      get_relative_url(SCRIPT, page.url))


on_page_content = CombinedEvent(before_search, short_view)


def on_env(env, **_):
    if problems:
        raise PluginError("the short view (tools/essentials), fix these:\n  " + "\n  ".join(problems))
