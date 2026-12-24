"""Pick the questions once, before any model has been scored.

Usage: prep_questions.py DATA_DIR OUT.json
Seed and sizes are fixed here. Half "a" is for choosing thresholds, half "b" is held out.
ARC-Easy (allenai/ai2_arc, CC BY-SA 4.0), SQuAD 1.1 (rajpurkar/squad, CC BY-SA 4.0).
"""
import json, random, sys
import pyarrow.parquet as pq

data, out = sys.argv[1], sys.argv[2]
rng = random.Random(1227)
arc = pq.read_table(f"{data}/arc-easy-test.parquet").to_pylist()
arc = [r for r in arc if r["answerKey"] in r["choices"]["label"] and len(r["question"]) < 600]
rng.shuffle(arc)
mc = [{"id": r["id"], "q": r["question"], "choices": r["choices"]["text"],
       "gold": r["choices"]["label"].index(r["answerKey"]), "half": "ab"[i % 2]}
      for i, r in enumerate(arc[:600])]
squad = pq.read_table(f"{data}/squad-validation.parquet").to_pylist()
rng.shuffle(squad)
seen, gen = set(), []
for r in squad:  # one question per paragraph
    if r["context"] in seen or len(r["context"]) > 900:
        continue
    seen.add(r["context"])
    gen.append({"id": r["id"], "context": r["context"], "q": r["question"],
                "answers": sorted(set(r["answers"]["text"])), "half": "ab"[len(gen) % 2]})
    if len(gen) == 300:
        break
json.dump({"mc": mc, "gen": gen}, open(out, "w"), ensure_ascii=False, separators=(",", ":"))
print(len(mc), "multiple choice,", len(gen), "short answer")
