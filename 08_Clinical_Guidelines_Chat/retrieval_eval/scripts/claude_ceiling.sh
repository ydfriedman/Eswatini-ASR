#!/usr/bin/env bash
# Claude ceiling test: the full app pipeline (planner, retrieval on chunks_v4, answer, validation) with Claude for both
# model calls. Runs on the Mac; bge-m3 query embeddings come from Ollama on the GPU instance through an SSH tunnel
# (local port 11435), so the API key never leaves the Mac.
# usage: claude_ceiling.sh HOST LABEL [IDS]   (IDS: comma-separated subset, e.g. a smoke test; default all, 4 streams)
set -uo pipefail
H=$1; LABEL=$2; IDS=${3:-}
R=$(cd "$(dirname "$0")/.." && pwd)
APP=$R/work/claude_v4/app
OUT=$R/results/claude
mkdir -p "$OUT/logs"
ssh -i ~/.ssh/medgemma-review.pem -o ExitOnForwardFailure=yes -N -L 11435:localhost:11434 "ubuntu@${H}" &
TUNNEL=$!
trap 'kill $TUNNEL 2>/dev/null' EXIT
for i in $(seq 1 30); do curl -s -m 2 localhost:11435/api/version > /dev/null && break; sleep 1; done
export EXP_BACKEND=anthropic EXP_LLAMA_HELPERS=1 EMBEDDING_NUM_GPU=99 LLM_BASE_URL=http://localhost:11435 \
       LLM_MODEL=claude-opus-5-5 ANTHROPIC_KEY_FILE=$R/../.anthropic_key
Q=$R/../benchmark_review/revised_questions.jsonl
if [ -n "$IDS" ]; then
  python3 "$R/scripts/answer_run.py" "$APP" "$Q" "$OUT/ans_$LABEL.jsonl" --label "$LABEL" --ids "$IDS" \
    > "$OUT/logs/$LABEL.log" 2>&1
else
  python3 - "$Q" "$OUT" <<'EOF'
import json, sys
ids = [json.loads(l)['id'] for l in open(sys.argv[1]) if l.strip()]
for k in range(4):
    open(f'{sys.argv[2]}/logs/ids_{k}.txt', 'w').write(','.join(ids[k::4]))
EOF
  pids=()
  for k in 0 1 2 3; do
    python3 "$R/scripts/answer_run.py" "$APP" "$Q" "$OUT/ans_${LABEL}_part$k.jsonl" --label "$LABEL" \
      --ids "$(cat "$OUT/logs/ids_$k.txt")" > "$OUT/logs/${LABEL}_$k.log" 2>&1 &
    pids+=($!)
  done
  wait "${pids[@]}"
  cat "$OUT"/ans_${LABEL}_part*.jsonl > "$OUT/ans_$LABEL.jsonl" && rm "$OUT"/ans_${LABEL}_part*.jsonl
fi
echo "$LABEL: $(wc -l < "$OUT/ans_$LABEL.jsonl") answers"
