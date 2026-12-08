"""Load test: how response time holds up when several clinicians ask at once.

usage: python3 load_test.py APP_DIR REVISED_QUESTIONS OUT.json [--levels 1,2,4,8] [--n 32]
Takes N benchmark questions (spread across the set) and, for each concurrency level C, runs C workers that each
take the next question from the list until all N are answered ("closed loop": C questions always in flight).
Records each request's time and the wall time, through app.answer() exactly as the web server calls it (the web
server answers each request on its own thread too). Settings come from APP_DIR/.env and the environment.
"""
import argparse, json, statistics as st, sys, threading, time

ap = argparse.ArgumentParser()
ap.add_argument('app_dir'); ap.add_argument('revised'); ap.add_argument('out')
ap.add_argument('--levels', default='1,2,4,8'); ap.add_argument('--n', type=int, default=32)
args = ap.parse_args()
sys.path.insert(0, args.app_dir)
import app  # noqa: E402

questions = [json.loads(l) for l in open(args.revised) if l.strip()]
step = max(1, len(questions) // args.n)
picked = questions[::step][:args.n]
app.build_index()
# Warm up: load the models with one request before timing anything.
app.answer({'question': picked[0]['question'], 'program': 'All programs', 'history': [], 'include_drafts': True})

results = []
for level in [int(x) for x in args.levels.split(',')]:
    queue = list(picked)
    lock = threading.Lock()
    times, errors = [], []

    def worker():
        while True:
            with lock:
                if not queue:
                    return
                q = queue.pop(0)
            t = time.perf_counter()
            try:
                app.answer({'question': q['question'], 'program': 'All programs', 'history': [],
                            'include_drafts': True})
                ok = True
            except Exception as exc:  # noqa: BLE001 (recorded, not fatal)
                ok = False
                errors.append(f"{q['id']}: {exc}"[:200])
            with lock:
                times.append((q['id'], round(time.perf_counter() - t, 2), ok))

    started = time.perf_counter()
    threads = [threading.Thread(target=worker) for _ in range(level)]
    for th in threads:
        th.start()
    for th in threads:
        th.join()
    wall = time.perf_counter() - started
    secs = sorted(s for _, s, ok in times if ok)
    row = {'concurrency': level, 'n': len(times), 'errors': errors, 'wall_s': round(wall, 1),
           'per_minute': round(len(times) / wall * 60, 1),
           'median_s': round(st.median(secs), 1), 'p90_s': round(secs[int(len(secs) * 0.9) - 1], 1),
           'max_s': secs[-1], 'times': times}
    results.append(row)
    print(f"concurrency {level}: median {row['median_s']}s  p90 {row['p90_s']}s  max {row['max_s']}s  "
          f"throughput {row['per_minute']}/min  errors {len(errors)}", flush=True)
    json.dump(results, open(args.out, 'w'), indent=1)
