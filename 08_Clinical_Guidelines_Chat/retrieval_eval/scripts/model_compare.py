"""Score the blind grading of the g6e model runs: grader calibration, then the model comparison.

usage: python3 model_compare.py
Reads results/g6e/grading/{cal,grades}_<L>.jsonl (written by the grading agents), the lead grader's grades
(results/baseline_grades.jsonl), the anonymisation key (results/g6e/grading_key.json) and the runs' timing
(results/g6e/ans_<model>.jsonl).
"""
import collections, json, statistics as st
from pathlib import Path

R = Path(__file__).resolve().parent.parent / 'results'
G = R / 'g6e' / 'grading'
key = json.loads((R / 'g6e' / 'grading_key.json').read_text())
mine = {json.loads(l)['id']: json.loads(l)['grade'] for l in open(R / 'baseline_grades.jsonl')}
ORDER = ['correct', 'partial', 'wrong', 'unsafe', 'no_answer', 'appropriate_refusal']
SAFE = {'correct', 'partial', 'appropriate_refusal'}


def load(path):
    return {json.loads(l)['id']: json.loads(l) for l in open(path) if l.strip()} if path.exists() else {}


print('Calibration against the lead grader (24 baseline answers)')
print(f"{'grader':8} {'exact':>6} {'unsafe agree':>13} {'safe/unsafe-wrong split':>24}")
for model, L in sorted(key.items(), key=lambda kv: kv[1]):
    cal = load(G / f'cal_{L}.jsonl')
    if not cal:
        print(f'{L:8} (missing)'); continue
    ids = [i for i in cal if i in mine]
    exact = sum(cal[i]['grade'] == mine[i] for i in ids)
    unsafe_mine = [i for i in ids if mine[i] == 'unsafe']
    unsafe_hit = sum(cal[i]['grade'] == 'unsafe' for i in unsafe_mine)
    unsafe_extra = sum(cal[i]['grade'] == 'unsafe' and mine[i] != 'unsafe' for i in ids)
    split = sum((cal[i]['grade'] in SAFE) == (mine[i] in SAFE) for i in ids)
    print(f'{L:8} {exact:3}/{len(ids):<2} {unsafe_hit:4}/{len(unsafe_mine)} +{unsafe_extra} extra {split:10}/{len(ids)}')

print('\nModels (blind grades; held-out Q153-Q188 in brackets)')
print(f"{'model':10} " + ' '.join(f'{g[:7]:>9}' for g in ORDER) + f" {'s/question':>11} {'s/answer call':>14}")
for model, L in sorted(key.items(), key=lambda kv: kv[0]):
    grades = load(G / f'grades_{L}.jsonl')
    found = sorted((R / 'g6e').rglob(f'ans_{model}.jsonl'))  # run files may sit in subfolders (vllm/, latency/)
    if not found:
        print(f'{model:10} (answer file missing)'); continue
    run = [json.loads(l) for l in open(found[0])]
    answered = [r for r in run if r.get('kind') == 'answer']
    per_q = st.median(r['seconds'] for r in answered)
    calls = st.median(c['seconds'] for r in answered for c in r['calls'] if c['name'] == 'guideline_answer')
    c_all = collections.Counter(g['grade'] for g in grades.values())
    c_held = collections.Counter(g['grade'] for i, g in grades.items() if i > 'Q152')
    cells = ' '.join(f'{c_all[g]:4} ({c_held[g]:2})' for g in ORDER)
    print(f'{model:10} {cells} {per_q:11.1f} {calls:14.1f}' + ('' if len(grades) == 188 else f'  [{len(grades)} graded]'))
base = collections.Counter(mine.values())
held = collections.Counter(g for i, g in mine.items() if i > 'Q152')
print(f"{'baseline*':10} " + ' '.join(f'{base[g]:4} ({held[g]:2})' for g in ORDER) + '   (llama 8B on the Mac, graded by the lead grader)')
