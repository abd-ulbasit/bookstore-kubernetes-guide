"""The gate's question set: the held-out half of the multiple choice questions
(300) and all 300 short answers.

Usage: make_set.py QUESTIONS_JSON OUT.json
"""
import json
import sys

q = json.load(open(sys.argv[1]))
json.dump({"mc": [m for m in q["mc"] if m["half"] == "b"], "gen": q["gen"]},
          open(sys.argv[2], "w"), ensure_ascii=False, separators=(",", ":"))
