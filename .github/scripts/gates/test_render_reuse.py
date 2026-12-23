"""One gate run renders each chart and overlay once (gate_render.reuse_renders)."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent))

import gate_render as gr  # noqa: E402

TOOL = '#!/bin/sh\necho run >> "$(dirname "$0")/calls"\necho "kind: Namespace # $*"\n'


class Reuse(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tool = self.root / "tool"
        self.tool.write_text(TOOL, encoding="utf-8")
        self.tool.chmod(0o755)

    def calls(self):
        return len((self.root / "calls").read_text().splitlines())

    def render(self, overlay="a"):
        return gr.render_overlay(self.root / overlay, str(self.tool))

    def test_the_same_overlay_is_built_once_inside_the_block(self):
        with gr.reuse_renders():
            self.assertEqual(self.render().text, self.render().text)
            self.assertNotEqual(self.render("b").text, self.render("a").text)
        self.assertEqual(self.calls(), 2)

    def test_nothing_is_kept_outside_it(self):
        self.render()
        with gr.reuse_renders():
            self.render()
        self.render()
        self.assertEqual(self.calls(), 3)

    def test_the_registry_gate_uses_it(self):
        text = (HERE.parent / "registry_gate.py").read_text(encoding="utf-8")
        self.assertIn("gr.reuse_renders():", text)


if __name__ == "__main__":
    unittest.main()
