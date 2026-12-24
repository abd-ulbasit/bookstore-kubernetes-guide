"""MkDocs hook: put the drawn diagrams into the pages.

`node tools/diagrams/draw.mjs` (`make diagrams`) has drawn every ```mermaid
block and named each drawing by the SHA-256 of its source. This hook finds the
drawing of a block by that name and writes it into the page, in a figure with
the same facts as text. It draws nothing itself: a drawing that is missing
fails the build. Under `mkdocs serve` it runs that program before each build,
so that an edited block is drawn again.

Loaded by `hooks:` in mkdocs.yml. Needs nothing that MkDocs does not install.
"""

import hashlib
import json
import os
import subprocess
from collections import Counter
from html import escape, unescape
from pathlib import Path

from mkdocs.exceptions import PluginError
from mkdocs.structure.files import File
from mkdocs.utils import get_relative_url

HERE = Path(__file__).resolve().parent
CACHE = Path(os.environ.get("DIAGRAMS_CACHE", HERE / ".cache"))
ICONS = "assets/diagrams/"
NOTICES = {"NOTICE.txt": HERE / "NOTICE.md", "LICENSE-kubernetes-icons.txt": HERE / "icons/kubernetes/LICENSE"}

serving = False
problem = ""  # why drawing while serving did not work
current = None  # the page that MkDocs is rendering
seen = Counter()
MISSING = "no drawing for the mermaid block that starts with"


def on_startup(command, dirty):
    global serving
    serving = command == "serve"


def on_pre_build(config):
    """While serving, draw what was edited since the last build."""
    global problem
    problem = redraw() if serving else ""


def on_config(config):
    fences = config["mdx_configs"].setdefault("pymdownx.superfences", {}).setdefault("custom_fences", [])
    fences[:] = [f for f in fences if f["name"] != "mermaid"]
    fences.append({"name": "mermaid", "class": "mermaid", "format": figure})
    return config


def on_files(files, config):
    """The icons that the drawings point at, with their notices."""
    for icon in sorted((CACHE / "icons").glob("*.svg")):
        files.append(File.generated(config, ICONS + icon.name, abs_src_path=str(icon)))
    for name, source in NOTICES.items():
        files.append(File.generated(config, ICONS + name, content=source.read_text(encoding="utf-8")))
    return files


def on_page_markdown(markdown, page, config, files):
    global current
    current = page
    seen.clear()


def on_page_content(html, page, config, files):
    """Superfences also formats a block that it then shows as code, and it
    swallows exceptions. So what is missing is looked for in the finished page."""
    if MISSING in html:
        first = html.split(MISSING, 1)[1].split("</p>", 1)[0].strip()
        raise PluginError(f"{page.file.src_uri}: {MISSING} {unescape(first)!r}. "
                          f"Run `make diagrams` (it needs Node), then build again.{problem}")


def redraw():
    """Draw what is new. Returns what went wrong, or an empty string."""
    try:
        run = subprocess.run([os.environ.get("NODE", "node"), str(HERE / "draw.mjs")],
                             capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"\n{error}"
    return f"\n{run.stderr.strip()}" if run.returncode else ""


def figure(source, language, css_class, options, md, **kwargs):
    """What superfences puts in the page for one ```mermaid block."""
    name = hashlib.sha256(source.encode("utf-8")).hexdigest()
    picture = CACHE / f"{name}.svg"
    if not picture.exists():
        first = next((line for line in source.splitlines() if line.strip()), "")
        return f"<p>{MISSING} {escape(first)}</p>"
    svg = picture.read_text(encoding="utf-8")
    facts = json.loads(picture.with_suffix(".json").read_text(encoding="utf-8"))
    seen[name] += 1
    ident = f"dg-{name[:10]}" + (f"-{seen[name]}" if seen[name] > 1 else "")
    icons = get_relative_url(ICONS, current.url) if current else ICONS
    svg = svg.strip().replace("@icons@/", icons.rstrip("/") + "/").replace("@id@", ident)
    text = "".join(f"<li>{escape(line, quote=False)}</li>" for line in facts["text"])
    # On A4 paper this one gets text under about 5 pt, so its words are printed too.
    small = min(700 / facts["width"], 980 / facts["height"]) < 0.6
    # data-search-exclude: the words of a drawing do not belong in the search index.
    return (
        f'<figure class="dg{" dg-small" if small else ""}" data-search-exclude style="--dg-min:{facts["min"]}px;--dg-max:{facts["width"]}px">'
        f'<div class="dg-view">{svg}</div>'
        f'<details class="dg-text"><summary>Read this diagram as text</summary><ul>{text}</ul></details>'
        "</figure>"
    )
