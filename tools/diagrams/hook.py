"""MkDocs hook: put the drawn diagrams into the pages.

`node tools/diagrams/draw.mjs` (`make diagrams`) has drawn every ```mermaid
block and named each drawing by the SHA-256 of its source. This hook finds the
drawing of a block by that name and writes it into the page, in a figure with
the same facts as text. It draws nothing itself: a drawing that is missing
fails the build. Under `mkdocs serve` it runs that program before each build,
so that an edited block is drawn again.

It also serves the site's two fonts, so that no page asks another host for
them: the woff2 files of the locked @fontsource packages and a stylesheet with
one @font-face per file, in assets/fonts/. mkdocs.yml loads that stylesheet and
sets `theme.font: false`.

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
FONTS = "assets/fonts/"
PACKAGES = HERE / "node_modules/@fontsource"
# The styles that the site got from Google Fonts until it served them itself:
# family, package, weights. A browser downloads a file only when a page shows a
# character of its set in that weight and style.
FAMILIES = (("Roboto", "roboto", (300, 400, 700)), ("Roboto Mono", "roboto-mono", (400, 700)))
# Every page shows body text and bold text, so every page asks for these two at
# once, before it has read the stylesheet. Without that, the first paint comes
# before them and the text moves when they arrive (measured, docs/adr/0012).
PRELOAD = ("roboto-latin-400-normal.woff2", "roboto-latin-700-normal.woff2")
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
    fonts(files, config)
    return files


def fonts(files, config):
    """The font files, their stylesheet and their licences."""
    rules = [':root{--md-text-font:"Roboto";--md-code-font:"Roboto Mono"}']
    for family, package, weights in FAMILIES:
        folder = PACKAGES / package
        if not (folder / "unicode.json").is_file():
            raise PluginError(f"no font package in {folder}. Run `make diagrams` (it needs Node), then build again.")
        # In the file's own order, which ends with latin: where two sets hold a
        # character, a browser takes the one that is declared later.
        sets = json.loads((folder / "unicode.json").read_text(encoding="utf-8"))
        for style in ("normal", "italic"):
            for weight in weights:
                for name, characters in sets.items():
                    file = f"{package}-{name}-{weight}-{style}.woff2"
                    source = folder / "files" / file
                    if not source.is_file():
                        raise PluginError(f"the font package has no {source}")
                    files.append(File.generated(config, FONTS + file, abs_src_path=str(source)))
                    rules.append(f'@font-face{{font-family:"{family}";font-style:{style};font-weight:{weight};'
                                 f'font-display:fallback;src:url({file}) format("woff2");unicode-range:{characters}}}')
        # The SIL Open Font License asks for its text and the copyright line
        # wherever the files go.
        licence = (folder / "LICENSE").read_text(encoding="utf-8")
        files.append(File.generated(config, f"{FONTS}LICENSE-{package}.txt", content=licence))
    files.append(File.generated(config, FONTS + "fonts.css", content="\n".join(rules) + "\n"))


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


def on_post_page(output, page, config):
    """Ask for the two fonts ahead of the stylesheets. `crossorigin` even for a
    file of this site: a font is fetched without credentials, and without it
    the browser would load the file a second time."""
    links = "".join(f'<link rel="preload" href="{get_relative_url(FONTS + name, page.url)}" '
                    'as="font" type="font/woff2" crossorigin>' for name in PRELOAD)
    return output.replace('<link rel="stylesheet"', links + '<link rel="stylesheet"', 1)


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
