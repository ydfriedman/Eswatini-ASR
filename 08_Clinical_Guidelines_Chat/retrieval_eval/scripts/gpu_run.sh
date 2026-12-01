#!/usr/bin/env bash
# Run the benchmark on a GPU server with one answer model; records answers, per-call timings and the GPU setup.
#
# usage (on the server, from the bundle folder): ./gpu_run.sh MODEL LABEL [IDS]
#   MODEL  an Ollama tag, e.g. llama3.1:8b, qwen3:14b, qwen3:32b
#   LABEL  name for the result file results/ans_<LABEL>.jsonl (resumes if it exists)
#   IDS    optional comma-separated question ids (smoke test), e.g. Q001,Q040,Q138
# Layout expected next to this script: app/ (experiment copy with its index and .env), chunks_v3/chunks.jsonl,
# answer_run.py, revised_questions.jsonl. Embeddings stay on the CPU (EMBEDDING_NUM_GPU=0), as in production.
set -euo pipefail
cd "$(dirname "$0")"
MODEL=$1; LABEL=$2; IDS=${3:-}
mkdir -p results logs
export LLM_MODEL=$MODEL
THINK=""
if [[ $MODEL != llama* ]]; then
  export EXP_LLAMA_HELPERS=1   # same prompt additions and clean-up as the llama baseline
fi
if [[ $MODEL == qwen3* ]]; then
  export EXP_THINK=0           # Qwen3 thinking mode off (other models have none; sending it can be rejected)
  THINK=',"think":false'
fi
# Load the model with the app's context size so the first question does not pay the load time.
curl -s localhost:11434/api/chat -d "{\"model\":\"$MODEL\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"ok\"}],\"options\":{\"num_ctx\":16384,\"num_predict\":1}$THINK}" >/dev/null
{ date -u; nvidia-smi --query-gpu=name,memory.total,memory.used,driver_version --format=csv; ollama --version; ollama ps; } \
  > "logs/${LABEL}_setup.txt" 2>&1
python3 answer_run.py app revised_questions.jsonl "results/ans_${LABEL}.jsonl" --label "$LABEL" ${IDS:+--ids "$IDS"} \
  > "logs/${LABEL}.log" 2>&1
grep -v '^\[' "logs/${LABEL}.log" | tail -3
python3 - "$LABEL" <<'EOF'
import json, statistics as st, sys
rows = [json.loads(l) for l in open(f'results/ans_{sys.argv[1]}.jsonl')]
ans = [r for r in rows if r.get('kind') == 'answer']
calls = [c for r in ans for c in r['calls'] if c['name'] == 'guideline_answer']
print(f"{len(rows)} questions, {len(ans)} answered, errors {sum(bool(r.get('error')) for r in rows)}")
if ans:
    t = sorted(r['seconds'] for r in ans)
    print(f"per question: median {st.median(t):.1f}s  p90 {t[int(len(t) * .9)]:.1f}s  max {t[-1]:.1f}s")
    c = sorted(x['seconds'] for x in calls)
    print(f"answer calls: median {st.median(c):.1f}s  p90 {c[int(len(c) * .9)]:.1f}s  (retries included: {len(c)} calls)")
EOF
