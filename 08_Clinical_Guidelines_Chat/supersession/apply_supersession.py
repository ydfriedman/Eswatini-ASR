"""Build a chunk file without superseded guidance, from chunks_v3 and the reviewed decisions.

usage: python3 apply_supersession.py [--chunks ../chunks_v3/chunks.jsonl] [--decisions decisions.jsonl]
                                     [--out ../chunks_v4/chunks.jsonl] [--review REVIEW.md]

Each decision (one JSON object per line in decisions.jsonl) names a chunk and either
  - "omit": drop the chunk, or
  - "remove_text": delete the exact substrings in "remove" from the chunk's text (applied in order; each must occur
    exactly once at the time it is removed).
A decision applies to every chunk of the same document whose text is identical (re-extracted tables are stored as
several parts with the same text). Nothing is ever added: superseded text is only taken out.

For edited chunks the embedding text (embed_text) is updated too: verbatim removals are applied where they occur,
and embedding lines made mostly of removed text are dropped. Lines that still contain a removed fragment are listed
in the review file so they can be checked. The html copy of an edited table is cleared (the app does not use it).
Neighbour links (prev_chunk_id / next_chunk_id) are re-pointed around omitted chunks.

The build stops with an error if any decision cannot be applied exactly, or if a chunk named as a replacement
(replaced_by) is itself omitted.
"""
import argparse, collections, json, re, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ap = argparse.ArgumentParser()
ap.add_argument('--chunks', default=str(HERE.parent / 'chunks_v3' / 'chunks.jsonl'))
ap.add_argument('--decisions', default=str(HERE / 'decisions.jsonl'))
ap.add_argument('--out', default=str(HERE.parent / 'chunks_v4' / 'chunks.jsonl'))
ap.add_argument('--review', default=str(HERE / 'REVIEW.md'))
args = ap.parse_args()

chunks = [json.loads(line) for line in open(args.chunks, encoding='utf-8') if line.strip()]
by_id = {c['chunk_id']: c for c in chunks}
decisions = [json.loads(line) for line in open(args.decisions, encoding='utf-8') if line.strip()]

same_text = collections.defaultdict(list)
for c in chunks:
    same_text[(c['doc_id'], c['text'])].append(c['chunk_id'])

WORD = re.compile(r'[0-9A-Za-z≤≥<>%./-]+')


def words(s):
    return [w.lower() for w in WORD.findall(s)]


def strip_md(s):
    """Rough plain-text form of a markdown fragment, to match it against embed_text."""
    s = re.sub(r'<br/?>', ' ', s)
    s = s.replace('|', ' ').replace('**', '').replace('>', ' ')
    return ' '.join(s.split())


omitted, edited, problems = set(), {}, []
targets = {}
for d in decisions:
    c = by_id.get(d['chunk_id'])
    if c is None:
        sys.exit(f"unknown chunk {d['chunk_id']}")
    group = same_text[(c['doc_id'], c['text'])]
    for cid in group:
        if cid in targets:
            sys.exit(f'{cid} is covered by two decisions ({targets[cid]} and {d["chunk_id"]})')
        targets[cid] = d['chunk_id']
    if d['action'] == 'omit':
        omitted.update(group)
    elif d['action'] == 'remove_text':
        text = c['text']
        for s in d['remove']:
            n = text.count(s)
            if n != 1:
                sys.exit(f"{d['chunk_id']}: removal found {n} times: {s[:90]!r}")
            text = text.replace(s, '')
        for cid in group:
            edited[cid] = (text, d['remove'])
    else:
        sys.exit(f"unknown action {d['action']} for {d['chunk_id']}")

for d in decisions:
    for r in d.get('replaced_by', []):
        if r in omitted:
            sys.exit(f"{d['chunk_id']}: its replacement {r} is itself omitted")
        if r not in by_id:
            sys.exit(f"{d['chunk_id']}: unknown replacement {r}")

leftovers = []
for cid, (new_text, removed) in edited.items():
    c = by_id[cid]
    c['text'] = new_text
    if c.get('html'):
        c['html'] = None
    emb = c.get('embed_text') or ''
    for s in removed:
        if s in emb:
            emb = emb.replace(s, '')
    removed_words = collections.Counter(w for s in removed for w in words(strip_md(s)))
    # Removed table rows appear in embed_text as "cell1 / cell2: column: value; ..." (or "cell1: ...").
    row_keys = []
    for s in removed:
        for row in s.split('\n'):
            if not row.strip().startswith('|'):
                continue
            cells = [x.strip().replace('\\*', '*') for x in row.strip().strip('|').split('|')]
            if len(cells) >= 2 and cells[0]:
                value = next((strip_md(x)[:80] for x in cells[1:] if strip_md(x)), '')
                row_keys.append(((f'{cells[0]} / {cells[1]}:', f'{cells[0]}:'), strip_md(cells[2])[:80] if len(cells) > 2 and strip_md(cells[2]) else value))
    # Prose removals: a line is dropped only when it and one removed fragment mostly consist of each other.
    prose = [set(words(strip_md(s))) for s in removed if not s.strip().startswith('|') and len(words(s)) >= 6]
    kept = []
    for line in emb.split('\n'):
        if any(line.startswith(labels) and value in strip_md(line) for labels, value in row_keys):
            continue
        lw = set(words(line))
        if len(lw) >= 6 and any(len(lw & p) / len(lw) >= 0.8 and len(lw & p) / len(p) >= 0.6 for p in prose):
            continue
        kept.append(line)
    emb = '\n'.join(kept)
    # Flag distinctive removed fragments (numbers with a unit or comparison) that are still in the embedding text.
    for s in removed:
        for frag in re.findall(r'(?:[<>≤≥]\s?\d[\d,.]*\s?(?:cells|copies|kg|years|IU|mg|%)?|\d[\d,.]*\s?(?:years|copies|cells|IU/m[lL]|kg))', s):
            if frag.strip() and frag in emb and frag not in new_text:
                leftovers.append((cid, frag.strip()))
    c['embed_text'] = emb

# Neighbour links around omitted chunks.
order = {}
for c in chunks:
    order.setdefault(c['doc_id'], []).append(c)
for cid in omitted:
    c = by_id[cid]
    prev_id, next_id = c.get('prev_chunk_id'), c.get('next_chunk_id')
    while prev_id in omitted:
        prev_id = by_id[prev_id].get('prev_chunk_id')
    while next_id in omitted:
        next_id = by_id[next_id].get('next_chunk_id')
    if prev_id and prev_id in by_id and by_id[prev_id].get('next_chunk_id') == cid:
        by_id[prev_id]['next_chunk_id'] = next_id
    if next_id and next_id in by_id and by_id[next_id].get('prev_chunk_id') == cid:
        by_id[next_id]['prev_chunk_id'] = prev_id
for c in chunks:
    for key in ('prev_chunk_id', 'next_chunk_id'):
        while c.get(key) in omitted:
            c[key] = by_id[c[key]].get(key)

out = Path(args.out)
out.parent.mkdir(parents=True, exist_ok=True)
kept_chunks = [c for c in chunks if c['chunk_id'] not in omitted]
with out.open('w', encoding='utf-8') as f:
    for c in kept_chunks:
        f.write(json.dumps(c, ensure_ascii=False) + '\n')

# Review file: one entry per decision, for the guideline team.
conf = collections.Counter(d['confidence'] for d in decisions)
lines = ['# Superseded guidance removed from the chatbot index', '',
         f'Generated by `apply_supersession.py` from `decisions.jsonl`. {len(decisions)} decisions: '
         f'{sum(d["action"] == "omit" for d in decisions)} whole passages omitted, '
         f'{sum(d["action"] == "remove_text" for d in decisions)} passages with specific sentences or table rows removed. '
         f'They apply to {len(omitted)} omitted and {len(edited)} edited chunk records '
         f'(identical duplicate parts included). Confidence: {conf["high"]} high, {conf["medium"]} medium.', '',
         'Nothing is added or reworded: superseded text is only removed. Each entry names the newer passage that '
         'states the current rule; that passage stays in the index.', '']
for d in sorted(decisions, key=lambda d: (d['chunk_id'].split('-')[0], d['chunk_id'])):
    c0 = json.loads(json.dumps(next(x for x in [by_id[d['chunk_id']]])))
    lines.append(f"## `{d['chunk_id']}` ({d['action'].replace('_', ' ')}, {d['confidence']} confidence)")
    lines.append(f"- **Where:** {c0['doc_id']}, p.{c0.get('page_start')}: {c0.get('heading_path')}")
    lines.append(f"- **Old rule:** {d['old_rule']}")
    lines.append(f"- **Current rule:** {d['new_rule']}")
    lines.append(f"- **Authority:** {d['authority']}")
    lines.append(f"- **Replaced by:** {', '.join('`' + r + '`' for r in d.get('replaced_by', []))}")
    if d['action'] == 'remove_text':
        for s in d['remove']:
            lines.append(f"- **Removed text:** `{' '.join(s.split())[:400]}`")
    if d.get('note'):
        lines.append(f"- **Note:** {d['note']}")
    lines.append('')
if leftovers:
    lines += ['## Embedding-text fragments left after removal (check)', '']
    for cid, frag in sorted(set(leftovers)):
        lines.append(f'- `{cid}`: "{frag}"')
Path(args.review).write_text('\n'.join(lines) + '\n', encoding='utf-8')

print(f'chunks in: {len(chunks)}  out: {len(kept_chunks)}  omitted: {len(omitted)}  edited: {len(edited)}  '
      f'embedding fragments to check: {len(set(leftovers))}')
