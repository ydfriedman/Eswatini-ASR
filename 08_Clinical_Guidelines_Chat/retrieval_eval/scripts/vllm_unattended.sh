#!/usr/bin/env bash
# Unattended vLLM tests: runs every model in MODELS, cleans up and shuts the instance down (its shutdown behaviour
# is Stop, so the disk and the results survive). Nobody needs to be connected.
# For each model:
#   - a 3-question smoke test (the model is skipped if fewer than 2 of 3 answer);
#   - run 1: all 188 questions one at a time;
#   - run 2: all 188 as 4 simultaneous streams;
#   - a load test at 1, 2, 4, 8 and 16 users.
# Then the model's files are deleted. At the end the instance shuts down after 60 minutes, leaving time to copy
# ~/eval_results off. Each model plans its own search queries (one model per vLLM server); bge-m3
# embeddings run on Ollama on the GPU. A 5-hour dead-man shutdown is set at the start in case anything hangs.
# Results end up in ~/eval_results (small); everything else this installs is removed.
# The app copy is built from the Patch 01-07 version (work/vllm_app_p07).
set -uo pipefail
cd "$(dirname "$0")"
D=$PWD
mkdir -p results logs
sudo shutdown -h +300 "vllm_unattended safety shutdown" > /dev/null 2>&1
export UV_INSTALL_DIR=$D/bin UV_PYTHON_INSTALL_DIR=$D/python UV_CACHE_DIR=$D/uvcache HF_HOME=$D/hf
VPID=""
stop_server() {  # only the vLLM server this script started, and its engine child processes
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
  # Leave an hour to copy ~/eval_results off; whoever copies them shuts the instance down straight after.
  sudo shutdown -c > /dev/null 2>&1; sudo shutdown -h +60 "vllm_unattended: results ready" > /dev/null 2>&1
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

export EXP_BACKEND=openai EXP_LLAMA_HELPERS=1 EMBEDDING_NUM_GPU=99

# label | Hugging Face model | extra env for the app
MODELS=(
  "qwen14_vllm|Qwen/Qwen3-14B-AWQ|EXP_THINK=0"
  "gptoss20_vllm|openai/gpt-oss-20b|EXP_REASONING_EFFORT=low"
)

for spec in "${MODELS[@]}"; do
  IFS='|' read -r LABEL MODEL EXTRA <<< "$spec"
  log "== $LABEL: starting $MODEL"
  unset EXP_THINK EXP_REASONING_EFFORT
  export LLM_MODEL=$MODEL $EXTRA
  .venv/bin/vllm serve "$MODEL" --host 127.0.0.1 --port 8001 --max-model-len 16384 --enable-prefix-caching \
    --gpu-memory-utilization 0.88 --max-num-seqs 16 > "logs/vllm_$LABEL.log" 2>&1 &
  VPID=$!
  up=0
  for i in $(seq 1 180); do
    curl -s -m 2 localhost:8001/v1/models > /dev/null 2>&1 && { up=1; break; }
    kill -0 $VPID 2>/dev/null || break
    sleep 10
  done
  if [ $up = 1 ]; then
    nvidia-smi --query-gpu=memory.used,memory.total --format=csv > "logs/gpu_$LABEL.txt"
    python3 answer_run.py app revised_questions.jsonl "results/smoke_$LABEL.jsonl" --label "smoke_$LABEL" \
      --ids Q001,Q040,Q101 > "logs/smoke_$LABEL.log" 2>&1
    ok=$(grep -c '"kind": "answer"' "results/smoke_$LABEL.jsonl" 2>/dev/null || echo 0)
    log "$LABEL smoke test: $ok/3 answered"
    if [ "$ok" -ge 2 ]; then
      python3 answer_run.py app revised_questions.jsonl "results/ans_${LABEL}_r1.jsonl" --label "${LABEL}_r1" \
        > "logs/${LABEL}_r1.log" 2>&1
      log "$LABEL run 1 done: $(wc -l < "results/ans_${LABEL}_r1.jsonl") questions"
      python3 - <<'EOF'
import json
ids = [json.loads(l)['id'] for l in open('revised_questions.jsonl') if l.strip()]
for k in range(4):
    open(f'logs/r2_ids_{k}.txt', 'w').write(','.join(ids[k::4]))
EOF
      pids=()
      for k in 0 1 2 3; do
        python3 answer_run.py app revised_questions.jsonl "results/ans_${LABEL}_r2_part$k.jsonl" \
          --label "${LABEL}_r2" --ids "$(cat logs/r2_ids_$k.txt)" > "logs/${LABEL}_r2_$k.log" 2>&1 &
        pids+=($!)
      done
      wait "${pids[@]}"
      cat results/ans_${LABEL}_r2_part*.jsonl > "results/ans_${LABEL}_r2.jsonl" && rm results/ans_${LABEL}_r2_part*.jsonl
      log "$LABEL run 2 done: $(wc -l < "results/ans_${LABEL}_r2.jsonl") questions"
      python3 load_test.py app revised_questions.jsonl "results/load_$LABEL.json" --levels 1,2,4,8,16 --n 32 \
        2>&1 | grep -v '^\[' > "logs/load_$LABEL.txt"
      log "$LABEL load test done"
    else
      log "$LABEL skipped after the smoke test"; tail -5 "logs/smoke_$LABEL.log" >> logs/progress.txt
    fi
  else
    log "$LABEL: vLLM did not start"; tail -20 "logs/vllm_$LABEL.log" >> logs/progress.txt
  fi
  stop_server
  rm -rf "$HF_HOME"/hub/models--* 2>/dev/null
done
log "all models done"
