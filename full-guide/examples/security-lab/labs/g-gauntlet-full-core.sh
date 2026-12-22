#!/usr/bin/env bash
# Appendix G gauntlet, the whole-pack smoke test for the core pack: see
# g-gauntlet-full.sh, which this runs. Not joined into ap-G.txt.
here=$(cd "$(dirname "$0")" && pwd)
G_FULL_PACK=core exec bash "$here/g-gauntlet-full.sh"
