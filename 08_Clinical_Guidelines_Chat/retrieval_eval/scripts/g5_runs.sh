#!/usr/bin/env bash
# Qwen3-14B-AWQ on vLLM (A10G 24 GB), chunks_v4, thinking off and on, two runs each (4 streams per run).
# Builds the chunks_v4 index with bge-m3 on the GPU first. Ollama (bge-m3) is left running at the end, because
# the Claude ceiling test on the Mac uses it through an SSH tunnel; cleanup and shutdown are done by hand.
# A 9-hour dead-man shutdown is set in case anything hangs. Results: ~/eval_results.
set -uo pipefail
cd "$(dirname "$0")"
D=$PWD
mkdir -p results logs
sudo shutdown -h +540 "g5_runs safety shutdown" > /dev/null 2>&1
export UV_INSTALL_DIR=$D/bin UV_PYTHON_INSTALL_DIR=$D/python UV_CACHE_DIR=$D/uvcache HF_HOME=$D/hf
VPID=""
stop_server() {
  [ -n "$VPID" ] || return 0
  pkill -P "$VPID" 2>/dev/null; kill "$VPID" 2>/dev/null; sleep 15
  pkill -9 -P "$VPID" 2>/dev/null; kill -9 "$VPID" 2>/dev/null; sleep 3; VPID=""
}
log() { echo "$(date -u +%H:%M) $*" | tee -a logs/progress.txt; }
finish() {
  log "finished"
  stop_server
  mkdir -p ~/eval_results && cp -r results logs ~/eval_results/ 2>/dev/null
  cp app/chunk_embeddings.sqlite ~/eval_results/ 2>/dev/null
  echo "done $(date -u)" > ~/eval_results/FINISHED
}
trap finish EXIT

if [ ! -x .venv/bin/vllm ]; then
  log "installing vLLM"
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh > logs/uv_install.txt 2>&1
  bin/uv venv --python 3.12 .venv > logs/venv.txt 2>&1
  bin/uv pip install --python .venv/bin/python vllm==0.34.0 > logs/pip.txt 2>&1
fi
log "vllm $(.venv/bin/python -c 'import vllm; print(vllm.__version__)' 2>&1 | tail -1)"

sudo systemctl enable --now ollama > /dev/null 2>&1
for i in $(seq 1 30); do curl -s -m 2 localhost:11434/api/version > /dev/null && break; sleep 2; done
ollama pull bge-m3:latest > logs/pull_bge.txt 2>&1
ollama list | grep -q bge-m3 || { log "bge-m3 missing: stopping"; exit 1; }

export EXP_BACKEND=openai EXP_LLAMA_HELPERS=1 EMBEDDING_NUM_GPU=99 LLM_TIMEOUT=900
log "building the chunks_v4 index"
.venv/bin/python -c "import sys; sys.path.insert(0, 'app'); import app; app.build_index()" > logs/index.txt 2>&1
log "index built: $(python3 -c "import sqlite3; print(sqlite3.connect('app/chunk_embeddings.sqlite').execute('select count(*) from chunks').fetchone()[0])" 2>&1)"

MODEL=Qwen/Qwen3-14B-AWQ
export LLM_MODEL=$MODEL
python3 - <<'EOF'
import json
ids = [json.loads(l)['id'] for l in open('revised_questions.jsonl') if l.strip()]
for k in range(4):
    open(f'logs/ids_{k}.txt', 'w').write(','.join(ids[k::4]))
EOF

# label | EXP_THINK | LLM_NUM_PREDICT | extra vLLM flags
CONFIGS=(
  "qwen14_v4_nothink|0|1200|"
  "qwen14_v4_think|1|7000|--reasoning-parser qwen3"
)
for spec in "${CONFIGS[@]}"; do
  IFS='|' read -r LABEL THINK PREDICT FLAGS <<< "$spec"
  export EXP_THINK=$THINK LLM_NUM_PREDICT=$PREDICT
  log "== $LABEL: starting"
  .venv/bin/vllm serve "$MODEL" --host 127.0.0.1 --port 8001 --max-model-len 20480 --enable-prefix-caching \
    --gpu-memory-utilization 0.85 --max-num-seqs 16 $FLAGS > "logs/vllm_$LABEL.log" 2>&1 &
  VPID=$!
  up=0
  for i in $(seq 1 180); do
    curl -s -m 2 localhost:8001/v1/models > /dev/null 2>&1 && { up=1; break; }
    kill -0 $VPID 2>/dev/null || break
    sleep 10
  done
  if [ $up = 1 ]; then
    nvidia-smi --query-gpu=memory.used,memory.total --format=csv > "logs/gpu_$LABEL.txt"
    .venv/bin/python answer_run.py app revised_questions.jsonl "results/smoke_$LABEL.jsonl" --label "smoke_$LABEL" \
      --ids Q001,Q040,Q101 > "logs/smoke_$LABEL.log" 2>&1
    ok=$(grep -c '"kind": "answer"' "results/smoke_$LABEL.jsonl" 2>/dev/null || echo 0)
    log "$LABEL smoke test: $ok/3 answered"
    if [ "$ok" -ge 2 ]; then
      for RUN in r1 r2; do
        pids=()
        for k in 0 1 2 3; do
          .venv/bin/python answer_run.py app revised_questions.jsonl "results/ans_${LABEL}_${RUN}_part$k.jsonl" \
            --label "${LABEL}_${RUN}" --ids "$(cat logs/ids_$k.txt)" > "logs/${LABEL}_${RUN}_$k.log" 2>&1 &
          pids+=($!)
        done
        wait "${pids[@]}"
        cat results/ans_${LABEL}_${RUN}_part*.jsonl > "results/ans_${LABEL}_${RUN}.jsonl" && rm results/ans_${LABEL}_${RUN}_part*.jsonl
        log "$LABEL $RUN done: $(wc -l < "results/ans_${LABEL}_${RUN}.jsonl") questions"
        cp -r results logs ~/eval_results/ 2>/dev/null || { mkdir -p ~/eval_results; cp -r results logs ~/eval_results/; }
      done
    else
      log "$LABEL skipped after the smoke test"; tail -5 "logs/smoke_$LABEL.log" >> logs/progress.txt
    fi
  else
    log "$LABEL: vLLM did not start"; tail -20 "logs/vllm_$LABEL.log" >> logs/progress.txt
  fi
  stop_server
done
log "all configs done"
