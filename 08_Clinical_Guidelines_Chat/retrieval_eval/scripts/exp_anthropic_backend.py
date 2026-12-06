
# ---- EXP_BACKEND=anthropic: send the model calls to the Claude API (ceiling test) ----
# (Appended to an experiment copy's app.py; not runnable on its own.)
# Same instructions, content and JSON schema as the other paths; the schema is enforced with structured outputs.
#   EXP_CLAUDE_MODEL (default claude-opus-5-5), EXP_CLAUDE_EFFORT (default high), EXP_CLAUDE_MAX_TOKENS (16000,
#   thinking included), ANTHROPIC_KEY_FILE (a file holding the API key; it is read, never logged).
# No server-side fallback model: a refusal is recorded as an error so every answer comes from the model tested.
# Embeddings still go to Ollama (embedding_request is unchanged).
_exp_claude_client = None
_exp_claude_lock = threading.Lock()

def _exp_claude():
    global _exp_claude_client
    with _exp_claude_lock:
        if _exp_claude_client is None:
            import anthropic
            key_file = os.environ.get('ANTHROPIC_KEY_FILE')
            key = Path(key_file).read_text().strip() if key_file else None
            _exp_claude_client = anthropic.Anthropic(api_key=key, max_retries=6, timeout=600.0)
        return _exp_claude_client

def _exp_anthropic_json(instructions, content, schema, name):
    import anthropic
    model = os.environ.get('EXP_CLAUDE_MODEL', 'claude-opus-5-5')
    started = time.perf_counter()
    try:
        response = _exp_claude().messages.create(
            model=model, max_tokens=int(os.environ.get('EXP_CLAUDE_MAX_TOKENS', '16000')),
            system=instructions,
            messages=[{'role': 'user', 'content': json.dumps(content, ensure_ascii=False)}],
            output_config={'effort': os.environ.get('EXP_CLAUDE_EFFORT', 'high'),
                           'format': {'type': 'json_schema', 'schema': schema}})
    except anthropic.BadRequestError as exc:
        raise RuntimeError(f'The Claude API rejected the request: {str(exc)[:300]}') from None
    except anthropic.APIStatusError as exc:
        raise RuntimeError(f'The Claude API failed ({exc.status_code}).') from None
    except anthropic.APIConnectionError:
        raise RuntimeError('Could not reach the Claude API.') from None
    finally:
        print(f'[Latency] Claude {name}: {time.perf_counter() - started:.3f}s', flush=True)
    _log_ollama_token_usage(name, model, response.usage.input_tokens, response.usage.output_tokens)
    if response.stop_reason == 'max_tokens':
        raise LengthLimitError('The model response reached its output limit before finishing. Please retry or start a new conversation.')
    if response.stop_reason == 'refusal':
        raise RuntimeError('The Claude API declined this request (refusal).')
    text = next((b.text for b in response.content if b.type == 'text'), '')
    if not text.strip():
        raise RuntimeError('The model server could not provide this answer. Please rephrase your question.')
    try:
        return json.loads(text)
    except ValueError:
        raise RuntimeError('The model server returned an unreadable answer. Please retry.') from None
