#!/usr/bin/env bash
# Qwen3-32B on vLLM (one GPU server). Everything this installs lives in this folder (uv, Python, the venv and the
# Hugging Face cache), so removing the folder removes it all. Embeddings stay on Ollama (bge-m3 on the GPU).
#  1. run r1: all 188 questions, one at a time.
#  2. run r2: all 188 questions as 4 simultaneous streams (4 processes on a quarter of the questions each),
#     so answers are produced under concurrent load, as in real use.
#  3. load test: 32 questions at 1, 2, 4, 8 and 16 simultaneous users.
set -euo pipefail
cd "$(dirname "$0")"
D=$PWD
mkdir -p results logs
export UV_INSTALL_DIR=$D/bin UV_PYTHON_INSTALL_DIR=$D/python UV_CACHE_DIR=$D/uvcache HF_HOME=$D/hf
if [ ! -x .venv/bin/vllm ]; then
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh > logs/uv_install.txt 2>&1
  bin/uv venv --python 3.12 .venv > logs/venv.txt 2>&1
  bin/uv pip install --python .venv/bin/python vllm==0.34.0 > logs/pip.txt 2>&1
fi
echo "vllm $(.venv/bin/python -c 'import vllm; print(vllm.__version__)')"

sudo systemctl enable --now ollama > /dev/null 2>&1
for i in $(seq 1 30); do curl -s -m 2 localhost:11434/api/version > /dev/null && break; sleep 2; done
ollama pull bge-m3:latest > logs/pull_bge.txt 2>&1
ollama list | grep -q bge-m3 || { echo "bge-m3 missing"; exit 1; }
echo "pulled bge-m3"

MODEL=Qwen/Qwen3-32B-AWQ
.venv/bin/vllm serve $MODEL --host 127.0.0.1 --port 8001 --max-model-len 16384 --enable-prefix-caching \
  --gpu-memory-utilization 0.88 --max-num-seqs 16 > logs/vllm.log 2>&1 &
VLLM_PID=$!
for i in $(seq 1 360); do
  curl -s -m 2 localhost:8001/v1/models > /dev/null 2>&1 && break
  kill -0 $VLLM_PID 2>/dev/null || { echo "vLLM exited"; tail -30 logs/vllm.log; exit 1; }
  sleep 10
done
curl -s localhost:8001/v1/models | head -c 200; echo
{ nvidia-smi --query-gpu=memory.used,memory.total --format=csv; } > logs/gpu_loaded.txt

export EXP_BACKEND=openai LLM_MODEL=$MODEL EXP_LLAMA_HELPERS=1 EXP_THINK=0 EMBEDDING_NUM_GPU=99

echo "== run r1 (one at a time)"
python3 answer_run.py app revised_questions.jsonl results/ans_vllm_r1.jsonl --label vllm_r1 > logs/vllm_r1.log 2>&1

echo "== run r2 (4 simultaneous streams)"
python3 - <<'EOF'
import json
ids = [json.loads(l)['id'] for l in open('revised_questions.jsonl') if l.strip()]
for k in range(4):
    open(f'logs/r2_ids_{k}.txt', 'w').write(','.join(ids[k::4]))
EOF
for k in 0 1 2 3; do
  python3 answer_run.py app revised_questions.jsonl results/ans_vllm_r2_part$k.jsonl --label vllm_r2 \
    --ids "$(cat logs/r2_ids_$k.txt)" > logs/vllm_r2_$k.log 2>&1 &
done
wait $(jobs -p | grep -v "^$VLLM_PID$") 2>/dev/null || true
while pgrep -f "answer_run.py app" > /dev/null; do sleep 5; done
cat results/ans_vllm_r2_part*.jsonl > results/ans_vllm_r2.jsonl

echo "== load test"
python3 load_test.py app revised_questions.jsonl results/load_vllm.json --levels 1,2,4,8,16 --n 32 \
  2>&1 | grep -v '^\[' | tee logs/load_vllm.txt

python3 - <<'EOF'
import json, statistics as st
for label in ('vllm_r1', 'vllm_r2'):
    rows = [json.loads(l) for l in open(f'results/ans_{label}.jsonl')]
    ans = [r for r in rows if r.get('kind') == 'answer']
    t = sorted(r['seconds'] for r in ans)
    print(f"{label}: {len(rows)} questions, {len(ans)} answered, errors {sum(bool(r.get('error')) for r in rows)}, "
          f"median {st.median(t):.1f}s p90 {t[int(len(t) * .9)]:.1f}s")
EOF
kill $VLLM_PID 2>/dev/null || true
touch logs/VLLM_DONE
