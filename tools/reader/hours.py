"""Read the "Estimated time" line of a chapter as minutes.

The line is written for people, so it comes in many shapes:

    **Estimated time:** ~30 min read · ~90 min hands-on
    **Estimated time:** about 45 min read, about 15 min hands-on (the lab ...)
    **Estimated time:** ~45 min read · half-day hands-on
    **Estimated time:** about 4 to 5 hours with the exercises (...)

What is counted: the reading time and the first hands-on or lab time. "half-day"
is 4 hours and a range is its middle. What a line adds in words ("plus step 7",
"10 minutes more for the engines") and how long a script ran on a runner are not
counted. A line without a reading time or a total gives None: the chapter has no
figure, and whoever shows a sum has to say so.
"""

from __future__ import annotations

import re
from pathlib import Path

HALF_DAY = 4 * 60
LINE = re.compile(r"^\*\*Estimated time:\*\*(.*?)(?=\n\s*\n|\n\*\*|\n#|\n- \*\*|\Z)", re.S | re.M)
RANGE = re.compile(r"(\d+)\s*(?:to|-|–)\s*(\d+)\s*hours?")
READ = re.compile(r"(\d+) min read")
HANDS_ON = re.compile(r"(?:(\d+) min|(\d+(?:\.\d+)?) h(?:ours?)?|(half-day))[ -](?:hands-on|lab)\b")


def minutes(chapter: str) -> int | None:
    """Minutes for one chapter's text, or None when its line has no figure."""
    found = LINE.search(chapter)
    if not found:
        return None
    text = " ".join(found.group(1).split())
    read = READ.search(text)
    if not read:
        whole = RANGE.search(text)
        return round((int(whole.group(1)) + int(whole.group(2))) / 2 * 60) if whole else None
    total = int(read.group(1))
    lab = HANDS_ON.search(text)
    if lab:
        mins, hours, half_day = lab.groups()
        total += int(mins) if mins else round(float(hours) * 60) if hours else HALF_DAY
    return total


def reading(chapter: str) -> int | None:
    """The reading minutes alone, or None when the line does not give them."""
    found = LINE.search(chapter)
    read = found and READ.search(" ".join(found.group(1).split()))
    return int(read.group(1)) if read else None


def chapters(guide: Path) -> dict[str, Path]:
    """{"02.07": path} for every numbered chapter."""
    return {f"{path.parent.name[:2]}.{path.name[:2]}": path
            for path in sorted(guide.glob("[0-9][0-9]-*/[0-9][0-9]-*.md"))}
