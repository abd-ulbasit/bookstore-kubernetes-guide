"""Tests for tools/diagrams/hook.py.

    make diagrams
    python -m unittest discover -s tools/diagrams/test

The first class builds small sites with made-up drawings. The second compares
the blocks that superfences finds, with the settings of mkdocs.yml, with the
ones that lib/fences.mjs finds. It runs Node ($NODE, or `node`).
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
TOOL = HERE.parents[1]
REPO = HERE.parents[3]

SVG = ('<svg viewBox="0 0 10 10" role="img" aria-labelledby="@id@-t"><title id="@id@-t">zebra</title>'
       '<image href="@icons@/redis.svg"/><text>quagga</text></svg>\n')
SETTINGS = """
site_name: x
theme: {name: material, font: false}
plugins: [search]
markdown_extensions: [pymdownx.superfences]
hooks: [%s]
"""


def fence(source):
    return f"```mermaid\n{source}\n```\n"


class Build(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="hook-"))
        self.addCleanup(shutil.rmtree, self.dir)
        (self.dir / "cache/icons").mkdir(parents=True)
        (self.dir / "cache/icons/redis.svg").write_text("<svg/>")
        (self.dir / "mkdocs.yml").write_text(SETTINGS % (TOOL / "hook.py"))

    def draw(self, source):
        name = hashlib.sha256(source.encode()).hexdigest()
        (self.dir / f"cache/{name}.svg").write_text(SVG)
        facts = {"title": "zebra", "text": ["a < b & okapi"], "icons": ["redis"], "width": 1200, "height": 300, "min": 1000}
        (self.dir / f"cache/{name}.json").write_text(json.dumps(facts))
        return "dg-" + name[:10]

    def build(self, **pages):
        for name, text in pages.items():
            page = self.dir / "docs" / name.replace("__", "/")
            page = page.with_name(page.name + ".md")
            page.parent.mkdir(parents=True, exist_ok=True)
            page.write_text(text)
        return subprocess.run([sys.executable, "-m", "mkdocs", "build", "--strict"], cwd=self.dir, text=True,
                              capture_output=True, env={**os.environ, "DIAGRAMS_CACHE": str(self.dir / "cache")})

    def test_a_drawing_goes_into_the_page(self):
        ident = self.draw("pie\n  a <br/> b")
        run = self.build(index="text\n", part__page=fence("pie\n  a <br/> b") + "\nmore\n\n" + fence("pie\n  a <br/> b"))
        self.assertEqual(run.returncode, 0, run.stderr)
        page = (self.dir / "site/part/page/index.html").read_text()
        self.assertEqual(page.count('<figure class="dg'), 2)
        self.assertNotIn('class="mermaid"', page)
        self.assertNotIn("@id@", page)
        # A second copy on one page has ids of its own.
        self.assertIn(f'id="{ident}-t"', page)
        self.assertIn(f'id="{ident}-2-t"', page)
        self.assertIn('href="../../assets/diagrams/redis.svg"', page)
        self.assertIn("a &lt; b &amp; okapi", page)
        for name in ("redis.svg", "NOTICE.txt", "LICENSE-kubernetes-icons.txt"):
            self.assertTrue((self.dir / "site/assets/diagrams" / name).is_file(), name)

    def test_the_site_serves_its_fonts(self):
        run = self.build(index="text\n", part__page="text\n")
        self.assertEqual(run.returncode, 0, run.stderr)
        fonts = self.dir / "site/assets/fonts"
        css = (fonts / "fonts.css").read_text()
        files = re.findall(r"url\(([^)]+)\)", css)
        for name in files:
            self.assertTrue((fonts / name).is_file(), name)
        # Each style that the site got from Google Fonts, in every character set.
        for family, package, weights in (("Roboto", "roboto", (300, 400, 700)), ("Roboto Mono", "roboto-mono", (400, 700))):
            sets = json.loads((TOOL / "node_modules/@fontsource" / package / "unicode.json").read_text())
            for style in ("normal", "italic"):
                for weight in weights:
                    for name, characters in sets.items():
                        self.assertIn(f'@font-face{{font-family:"{family}";font-style:{style};font-weight:{weight};'
                                      f'font-display:fallback;src:url({package}-{name}-{weight}-{style}.woff2) '
                                      f'format("woff2");unicode-range:{characters}}}', css)
            self.assertIn("SIL OPEN FONT LICENSE", (fonts / f"LICENSE-{package}.txt").read_text())
        self.assertIn(':root{--md-text-font:"Roboto";--md-code-font:"Roboto Mono"}', css)
        page = (self.dir / "site/part/page/index.html").read_text()
        for name in ("roboto-latin-400-normal.woff2", "roboto-latin-700-normal.woff2"):
            self.assertIn(f'<link rel="preload" href="../../assets/fonts/{name}" as="font" type="font/woff2" crossorigin>', page)
        self.assertNotIn("fonts.googleapis.com", page)

    def test_the_words_of_a_drawing_are_not_in_the_search_index(self):
        self.draw("pie")
        run = self.build(index="# Title\n\nbefore\n\n" + fence("pie") + "\nafter\n")
        self.assertEqual(run.returncode, 0, run.stderr)
        index = (self.dir / "site/search/search_index.json").read_text()
        self.assertIn("before", index)
        self.assertIn("after", index)
        for word in ("zebra", "quagga", "okapi", "Read this diagram"):
            self.assertNotIn(word, index)

    def test_a_missing_drawing_fails_the_build(self):
        run = self.build(index="text\n", part__page=fence("flowchart LR\n  a --> b"))
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("part/page.md: no drawing for the mermaid block that starts with 'flowchart LR'", run.stderr)
        self.assertIn("make diagrams", run.stderr)
        self.assertNotIn("Traceback", run.stderr)

    def test_a_block_that_is_shown_as_code_needs_no_drawing(self):
        run = self.build(index="text\n\n    ```mermaid\n    pie\n    ```\n\n````text\n```mermaid\npie\n```\n````\n")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertNotIn("<figure", (self.dir / "site/index.html").read_text())


NESTED = """
- item

    ```mermaid
    in a list
      deeper
    ```

    1. inner

        ```mermaid
        in a list in a list

        after a blank line
        ```

> ```mermaid
> in a quote
>
> with a blank line
> ```

> - item
>
>     ```mermaid
>     in a list in a quote
>     ```

!!! note "title"
    ```mermaid
    in an admonition
    ```

=== "tab"

    ~~~ mermaid
    with tildes
    ~~~

```{.mermaid}
in braces
```

```mermaid title="x"
code with a title, not a diagram
```

````markdown
```mermaid
shown as code
```
````

text

    ```mermaid
    indented code
    ```

- item

\t```mermaid
\tindented with\ta tab
\t```

```mermaid
never closed
"""


class Fences(unittest.TestCase):
    """Superfences decides what a diagram is; lib/fences.mjs must agree."""

    def setUp(self):
        import markdown
        from mkdocs.config import load_config
        config = load_config(str(REPO / "mkdocs.yml"))
        self.found = []

        def note(source, language, css_class, options, md, **kwargs):
            self.found.append(source)
            return f"<p>block-{len(self.found) - 1}-here</p>"

        settings = {**config.mdx_configs, "pymdownx.superfences": {
            "custom_fences": [{"name": "mermaid", "class": "mermaid", "format": note}]}}
        self.md = markdown.Markdown(extensions=config.markdown_extensions, extension_configs=settings)

    def superfences(self, text):
        self.found.clear()
        page = self.md.reset().convert(text)
        # It also formats a block that it then shows as code: ask the page.
        return sorted(self.found[int(n)] for n in re.findall(r"block-(\d+)-here", page))

    def test_in_lists_quotes_and_admonitions(self):
        script = (f"import {{ findFences }} from {json.dumps((TOOL / 'lib/fences.mjs').as_uri())};"
                  "import fs from 'node:fs';"
                  "console.log(JSON.stringify(findFences(fs.readFileSync(0, 'utf8')).map((f) => f.text)))")
        run = subprocess.run([os.environ.get("NODE", "node"), "--input-type=module", "-e", script],
                             input=NESTED, capture_output=True, text=True, check=True)
        expected = self.superfences(NESTED)
        self.assertIn("in a list in a list\n\nafter a blank line", expected)
        self.assertEqual(sorted(json.loads(run.stdout)), expected)

    def test_on_every_page_of_the_guide(self):
        index = TOOL / ".cache/index.json"
        self.assertTrue(index.is_file(), "run `make diagrams` first")
        drawn = {}
        for block in json.loads(index.read_text()):
            drawn.setdefault(block["page"], []).append(block["id"])
        found = {}
        docs = REPO / "full-guide"
        for path in sorted(docs.rglob("*.md")):
            text = re.sub(r"\A---[ \t]*\n.*?\n(?:-{3}|\.{3})[ \t]*\n", "", path.read_text(encoding="utf-8"), flags=re.S)
            sources = self.superfences(text) if "mermaid" in text else []
            if sources:
                found[path.relative_to(docs).as_posix()] = sorted(hashlib.sha256(s.encode()).hexdigest() for s in sources)
        self.assertGreater(len(found), 100)
        self.assertEqual(found, {page: sorted(ids) for page, ids in drawn.items()})


if __name__ == "__main__":
    unittest.main()
