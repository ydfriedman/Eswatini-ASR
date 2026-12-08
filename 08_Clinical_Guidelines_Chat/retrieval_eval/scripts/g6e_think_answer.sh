#!/usr/bin/env bash
# Qwen3-14B-AWQ on vLLM (g6e, L40S), chunks_v4, patches 01-08. Unattended; nobody needs to be connected.
#   A. Thinking for the answer only (EXP_THINK=1, EXP_PLANNER_THINK=0): smoke test, run 1 one question at a time
#      (real single-user times), run 2 as 4 streams, then a load test at 1, 2, 4 and 8 users.
#   B. Thinking off: load test at 1, 2, 4 and 8 users (its quality on chunks_v4 was graded on 6 Dec, runs P and Q).
# Builds the chunks_v4 index with bge-m3 on the GPU first. At the end it removes everything it installed, copies the
# results to ~/eval_results and shuts the instance down after 60 minutes (time to copy the results off). A 4-hour
# dead-man shutdown is set at the start.
set -uo pipefail
cd "$(dirname "$0")"
D=$PWD
mkdir -p results logs
sudo shutdown -h +240 "g6e_think_answer safety shutdown" > /dev/null 2>&1
export UV_INSTALL_DIR=$D/bin UV_PYTHON_INSTALL_DIR=$D/python UV_CACHE_DIR=$D/uvcache HF_HOME=$D/hf
VPID=""
stop_server() {
  [ -n "$VPID" ] || return 0
  pkill -P "$VPID" 2>/dev/null; kill "$VPID" 2>/dev/null; sleep 15
  pkill -9 -P "$VPID" 2>/dev/null; kill -9 "$VPID" 2>/dev/null; sleep 3; VPID=""
}
log() { echo "$(date -u +%H:%M) $*" | tee -a logs/progress.txt; }
finish() {
  log "cleanup"
  stop_server
  mkdir -p ~/eval_results && cp -r results logs ~/eval_results/ 2>/dev/null
  ollama rm bge-m3:latest > /dev/null 2>&1
  sudo systemctl stop ollama; sudo systemctl disable ollama > /dev/null 2>&1
  cd ~ && rm -rf "$D"
  echo "done $(date -u)" > ~/eval_results/FINISHED
  sudo shutdown -c > /dev/null 2>&1; sudo shutdown -h +60 "g6e_think_answer: results ready" > /dev/null 2>&1
}
trap finish EXIT

if [ ! -x .venv/bin/vllm ]; then
  log "installing vLLM"
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh > logs/uv_install.txt 2>&1
  bin/uv venv --python 3.12 .venv > logs/venv.txt 2>&1
  bin/uv pip install --python .venv/bin/python vllm==0.34.0 > logs/pip.txt 2>&1
fi
PY=.venv/bin/python   # has numpy (patch 08's fast vector search)
log "vllm $($PY -c 'import vllm; print(vllm.__version__)' 2>&1 | tail -1)"

sudo systemctl enable --now ollama > /dev/null 2>&1
for i in $(seq 1 30); do curl -s -m 2 localhost:11434/api/version > /dev/null && break; sleep 2; done
ollama pull bge-m3:latest > logs/pull_bge.txt 2>&1
ollama list | grep -q bge-m3 || { log "bge-m3 missing: stopping"; exit 1; }

export EXP_BACKEND=openai EXP_LLAMA_HELPERS=1 EMBEDDING_NUM_GPU=99 LLM_TIMEOUT=900
log "building the chunks_v4 index"
$PY -c "import sys; sys.path.insert(0, 'app'); import app; app.build_index()" > logs/index.txt 2>&1
log "index built: $(python3 -c "import sqlite3; print(sqlite3.connect('app/chunk_embeddings.sqlite').execute('select count(*) from chunks').fetchone()[0])" 2>&1)"

MODEL=Qwen/Qwen3-14B-AWQ
export LLM_MODEL=$MODEL
python3 - <<'EOF'
import json
ids = [json.loads(l)['id'] for l in open('revised_questions.jsonl') if l.strip()]
for k in range(4):
    open(f'logs/ids_{k}.txt', 'w').write(','.join(ids[k::4]))
EOF

start_server() {  # $1 label, $2 max model length, $3 extra flags
  .venv/bin/vllm serve "$MODEL" --host 127.0.0.1 --port 8001 --max-model-len "$2" --enable-prefix-caching \
    --gpu-memory-utilization 0.85 --max-num-seqs 16 $3 > "logs/vllm_$1.log" 2>&1 &
  VPID=$!
  for i in $(seq 1 180); do
    curl -s -m 2 localhost:8001/v1/models > /dev/null 2>&1 && { nvidia-smi --query-gpu=memory.used,memory.total --format=csv > "logs/gpu_$1.txt"; return 0; }
    kill -0 $VPID 2>/dev/null || break
    sleep 10
  done
  log "$1: vLLM did not start"; tail -20 "logs/vllm_$1.log" >> logs/progress.txt; return 1
}
save() { mkdir -p ~/eval_results && cp -r results logs ~/eval_results/ 2>/dev/null; }

# ---- A. Thinking for the answer only ----
LABEL=qwen14_v4_thinkans
export EXP_THINK=1 EXP_PLANNER_THINK=0 LLM_NUM_PREDICT=7000
log "== $LABEL: starting"
if start_server $LABEL 20480 "--reasoning-parser qwen3"; then
  $PY answer_run.py app revised_questions.jsonl "results/smoke_$LABEL.jsonl" --label "smoke_$LABEL" \
    --ids Q001,Q040,Q101 > "logs/smoke_$LABEL.log" 2>&1
  ok=$(grep -c '"kind": "answer"' "results/smoke_$LABEL.jsonl" 2>/dev/null || echo 0)
  log "$LABEL smoke test: $ok/3 answered"
  if [ "$ok" -ge 2 ]; then
    $PY answer_run.py app revised_questions.jsonl "results/ans_${LABEL}_r1.jsonl" --label "${LABEL}_r1" \
      > "logs/${LABEL}_r1.log" 2>&1
    log "$LABEL r1 (one at a time) done: $(wc -l < "results/ans_${LABEL}_r1.jsonl") questions"; save
    pids=()
    for k in 0 1 2 3; do
      $PY answer_run.py app revised_questions.jsonl "results/ans_${LABEL}_r2_part$k.jsonl" \
        --label "${LABEL}_r2" --ids "$(cat logs/ids_$k.txt)" > "logs/${LABEL}_r2_$k.log" 2>&1 &
      pids+=($!)
    done
    wait "${pids[@]}"
    cat results/ans_${LABEL}_r2_part*.jsonl > "results/ans_${LABEL}_r2.jsonl" && rm results/ans_${LABEL}_r2_part*.jsonl
    log "$LABEL r2 (4 streams) done: $(wc -l < "results/ans_${LABEL}_r2.jsonl") questions"; save
    $PY load_test.py app revised_questions.jsonl "results/load_$LABEL.json" --levels 1,2,4,8 --n 32 \
      2>&1 | grep -v '^\[' > "logs/load_$LABEL.txt"
    log "$LABEL load test done"; save
  else
    log "$LABEL skipped after the smoke test"; tail -5 "logs/smoke_$LABEL.log" >> logs/progress.txt
  fi
fi
stop_server

# ---- B. Thinking off: load test only ----
LABEL=qwen14_v4_nothink
export EXP_THINK=0 LLM_NUM_PREDICT=1200; unset EXP_PLANNER_THINK
log "== $LABEL: starting"
if start_server $LABEL 16384 ""; then
  $PY load_test.py app revised_questions.jsonl "results/load_$LABEL.json" --levels 1,2,4,8 --n 32 \
    2>&1 | grep -v '^\[' > "logs/load_$LABEL.txt"
  log "$LABEL load test done"; save
fi
stop_server
log "all done"
