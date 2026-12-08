
# ---- EXP_BACKEND=openai: send the model calls to an OpenAI-compatible server (vLLM) instead of Ollama ----
# (Appended to the experiment copy's app.py by make_exp_app.py; not runnable on its own.)
# Same request content, JSON schema and limits as the Ollama path:
#   response_format json_schema = Ollama's "format"; temperature 0, seed, top_p 0.9, repetition_penalty 1.1;
#   max_tokens = LLM_NUM_PREDICT. Qwen3 thinking is switched off via the chat template (EXP_THINK=0).
#   EXP_OPENAI_BASE (default http://localhost:8001/v1), EXP_OPENAI_MODEL (default: LLM_MODEL),
#   EXP_REASONING_EFFORT (gpt-oss: low|medium|high), EXP_PLANNER_THINK (0|1: overrides EXP_THINK for the search planner).
# Embeddings still go to Ollama (embedding_request is unchanged).
def _exp_openai_json(instructions, content, schema, name):
    model = (os.environ.get('EXP_OPENAI_MODEL') or os.environ.get('LLM_MODEL', DEFAULT_LLM_MODEL)).strip()
    base = os.environ.get('EXP_OPENAI_BASE', 'http://localhost:8001/v1').rstrip('/')
    body = {'model': model,
            'messages': [{'role': 'system', 'content': instructions},
                         {'role': 'user', 'content': json.dumps(content, ensure_ascii=False)}],
            'response_format': {'type': 'json_schema', 'json_schema': {'name': name, 'schema': schema}},
            'temperature': float(os.environ.get('EXP_TEMPERATURE', '0')), 'seed': 2231, 'top_p': 0.9,
            'repetition_penalty': 1.1, 'max_tokens': int(os.environ.get('LLM_NUM_PREDICT', '1200'))}
    think = os.environ.get('EXP_THINK')
    if name == 'retrieval_queries' and os.environ.get('EXP_PLANNER_THINK') in ('0', '1'):
        think = os.environ['EXP_PLANNER_THINK']  # e.g. thinking for the answer only: EXP_THINK=1 EXP_PLANNER_THINK=0
    if think in ('0', '1') and 'qwen3' in model.lower():
        body['chat_template_kwargs'] = {'enable_thinking': think == '1'}
    if os.environ.get('EXP_REASONING_EFFORT'):
        # Reasoning models whose thinking cannot be switched off (gpt-oss): low / medium / high.
        body['reasoning_effort'] = os.environ['EXP_REASONING_EFFORT']
    request = urllib.request.Request(base + '/chat/completions', data=json.dumps(body).encode(),
                                     headers={'Content-Type': 'application/json'})
    started = time.perf_counter()
    try:
        with urllib.request.urlopen(request, timeout=int(os.environ.get('LLM_TIMEOUT', '300'))) as response:
            data = json.load(response)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode(errors='replace')[:300]
        raise RuntimeError(f'The model server rejected the request ({exc.code}): {detail}') from None
    except (urllib.error.URLError, TimeoutError, ConnectionError):
        raise RuntimeError('Could not reach the model server.') from None
    finally:
        print(f'[Latency] vLLM {name}: {time.perf_counter() - started:.3f}s', flush=True)
    usage = data.get('usage') or {}
    _log_ollama_token_usage(name, model, usage.get('prompt_tokens'), usage.get('completion_tokens'))
    choice = (data.get('choices') or [{}])[0]
    if choice.get('finish_reason') == 'length':
        raise LengthLimitError('The model response reached its output limit before finishing. Please retry or start a new conversation.')
    text = (choice.get('message') or {}).get('content') or ''
    if not text.strip():
        raise RuntimeError('The model server could not provide this answer. Please rephrase your question.')
    try:
        return json.loads(text)
    except ValueError:
        raise RuntimeError('The model server returned an unreadable answer. Please retry.') from None
