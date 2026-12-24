#!/usr/bin/env bash
# Appendix G gauntlet, the whole-pack smoke test for the app pack: see
# g-gauntlet-full.sh, which this runs. Not joined into ap-G.txt. An inject and
# a check of this pack each take over a minute, so it gets a longer time budget.
here=$(cd "$(dirname "$0")" && pwd)
G_FULL_PACK=app G_FULL_BUDGET=3000 G_FULL_SLOW=240 exec bash "$here/g-gauntlet-full.sh"
