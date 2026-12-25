"""A chapter that shows a lab script's helpers says that the script runs them.

    python -m unittest discover -s .github/scripts/gates

A reader who types `until_ok ...` or `probe ...` gets "command not found" when
only the lab script defines the function. A chapter may show such a call if it
carries the sentence "Run it with its script." or defines the function itself.
Only the functions of the chapter's own scripts (labs/NN-MM*.sh) are looked
for, at the start of a command.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

GUIDE = Path(__file__).resolve().parents[3] / "full-guide"
LABS = GUIDE / "examples/security-lab/labs"
SENTENCE = "Run it with its script."
# The labs of Parts 16 and 17 need a cloud account and are not covered.
SKIPPED_PARTS = {"16", "17"}
# Scripts wrap these to add a flag or a guard; typed, they run the real tool.
PROGRAMS = {"cilium", "curl", "docker", "git", "helm", "kind", "kubectl",
            "terraform"}

FENCE = re.compile(r"^[ \t]*(`{3,}|~{3,})[ \t]*([\w-]*)")
DEFINITION = re.compile(r"(?:^|[;{]\s*)(?:function\s+)?([A-Za-z_]\w*)\s*\(\)",
                        re.MULTILINE)
HEREDOC = re.compile(r"(?<!<)<<-?\s*[\"']?([A-Za-z_]\w*)")


def shell_blocks(text):
    """The shell blocks of a chapter, without the recorded output blocks."""
    blocks, fence, keep, lines, previous = [], "", False, [], ""
    for line in text.splitlines():
        match = FENCE.match(line)
        if fence:
            if match and match[1].startswith(fence) and not match[2]:
                if keep:
                    blocks.append("\n".join(lines))
                fence, lines = "", []
            else:
                lines.append(line)
        elif match:
            fence = match[1]
            keep = (match[2] in ("sh", "bash", "shell", "zsh")
                    and "gate: output" not in previous)
        if line.strip():
            previous = line
    return blocks


def commands(block):
    """The lines of a block that the shell reads as commands."""
    end = None
    for line in block.splitlines():
        if end:
            if line.strip() == end:
                end = None
            continue
        if line.lstrip().startswith("#"):
            continue
        yield line
        found = HEREDOC.search(line)
        if found:
            end = found[1]


def undefined_calls(text, helpers):
    """The helpers that the chapter calls but does not define."""
    blocks = shell_blocks(text)
    defined = {name for block in blocks for name in DEFINITION.findall(block)}
    missing = helpers - defined - PROGRAMS
    if not missing:
        return set()
    call = re.compile(r"(?:^\s*|\$\(\s*|(?:\|\||&&)\s*)(%s)(?=\s|\)|$)"
                      % "|".join(sorted(missing)))
    return {name for block in blocks for line in commands(block)
            for name in call.findall(line)}


def chapters():
    """Each covered chapter with the functions of its own lab scripts."""
    for path in sorted(GUIDE.glob("[0-9][0-9]-*/[0-9][0-9]-*.md")):
        part, number = path.parent.name[:2], path.name[:2]
        if part in SKIPPED_PARTS:
            continue
        helpers = set()
        for script in LABS.glob(f"{part}-{number}*.sh"):
            helpers |= set(DEFINITION.findall(script.read_text()))
        if helpers:
            yield path, helpers


class ScriptHelpers(unittest.TestCase):
    def test_chapters_that_call_a_script_helper_name_the_script(self):
        found = []
        for path, helpers in chapters():
            text = path.read_text()
            if SENTENCE in " ".join(text.split()):
                continue
            names = undefined_calls(text, helpers)
            if names:
                found.append(f"{path.relative_to(GUIDE)}: {sorted(names)}")
        self.assertEqual(found, [], f'say "{SENTENCE}" or define the function')

    def test_a_chapter_without_the_sentence_fails(self):
        path, helpers = next((p, h) for p, h in chapters() if p.name.startswith(
            "07-running-a-message-pipeline"))
        without = path.read_text().replace(SENTENCE, "")
        self.assertNotIn(SENTENCE, without)
        self.assertLessEqual({"consume", "drain", "sql"},
                             undefined_calls(without, helpers))

    def test_a_definition_and_a_heredoc_are_not_calls(self):
        text = "```sh\nprobe() { :; }\nprobe a\n```\n"
        self.assertEqual(undefined_calls(text, {"probe"}), set())
        text = "```sh\ncat <<'EOF'\nprobe a\nEOF\n```\n"
        self.assertEqual(undefined_calls(text, {"probe"}), set())


if __name__ == "__main__":
    unittest.main()
