#!/usr/bin/env bash
# Latency tests for qwen3:32b on one GPU server (run from the bundle folder, with Ollama installed).
#  1. Single user, all 188 questions: answers with qwen3:32b, planner on llama3.1:8b, embeddings on the GPU.
#     The answers are also checked for quality (graded like the other runs).
#  2. Load test: 32 questions at 1, 2, 4 and 8 simultaneous users, same settings.
# Ollama server settings for both: 4 parallel slots per model, flash attention, 8-bit KV cache (halves the
# cache so 4 slots of the 16k context fit beside both models), up to 3 models loaded.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p results logs
sudo mkdir -p /etc/systemd/system/ollama.service.d
sudo tee /etc/systemd/system/ollama.service.d/eval.conf > /dev/null <<'EOF'
[Service]
Environment="OLLAMA_NUM_PARALLEL=4"
Environment="OLLAMA_FLASH_ATTENTION=1"
Environment="OLLAMA_KV_CACHE_TYPE=q8_0"
Environment="OLLAMA_MAX_LOADED_MODELS=3"
Environment="OLLAMA_KEEP_ALIVE=30m"
EOF
sudo systemctl daemon-reload && sudo systemctl enable --now ollama && sudo systemctl restart ollama
sleep 3
for m in bge-m3:latest llama3.1:8b qwen3:32b; do ollama pull "$m" > /dev/null 2>&1 && echo "pulled $m"; done

export EXP_PLANNER_MODEL=llama3.1:8b   # planner (search queries) on the small model, as in production today
export EMBEDDING_NUM_GPU=99            # embeddings on the GPU
# Warm the planner model with the app's context size.
curl -s localhost:11434/api/chat -d '{"model":"llama3.1:8b","stream":false,"messages":[{"role":"user","content":"ok"}],"options":{"num_ctx":16384,"num_predict":1}}' > /dev/null

echo "== test 1: single user, 188 questions"
./gpu_run2.sh qwen3:32b qwen32_fast
{ ollama ps; nvidia-smi --query-gpu=memory.used,memory.total --format=csv; } > logs/qwen32_fast_loaded.txt 2>&1

echo "== test 2: load test"
export LLM_MODEL=qwen3:32b EXP_LLAMA_HELPERS=1 EXP_THINK=0
python3 load_test.py app revised_questions.jsonl results/load_qwen32_fast.json --levels 1,2,4,8 --n 32 \
  2>&1 | grep -v '^\[' | tee logs/load_qwen32_fast.txt
touch logs/LATENCY_DONE
