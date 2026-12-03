#!/usr/bin/env bash
# Runs before every sandbox command. sandbox.sh passes the config file's values:
#  - LLM_API_KEY (api_key_file): exported for all agents. Keyless servers get
#    the placeholder "none".
#  - MODEL_URL (model_url): the model server, e.g. http://llm:8081. Becomes the
#    base URL of all three agents. Unset: the agents keep their own defaults.
#  - LLM_MODEL (model): Claude Code gets it through its model env vars; opencode
#    and Pi through the configs that agent-config.js writes.
set -euo pipefail

export LLM_API_KEY="${LLM_API_KEY:-none}"
export ANTHROPIC_API_KEY="$LLM_API_KEY" OPENAI_API_KEY="$LLM_API_KEY"

if [ -n "${MODEL_URL:-}" ]; then
  export LLM_ENDPOINT="$MODEL_URL" \
         OPENAI_BASE_URL="$MODEL_URL/v1" \
         ANTHROPIC_BASE_URL="$MODEL_URL" \
         OLLAMA_HOST="$MODEL_URL"
fi

if [ -n "${LLM_MODEL:-}" ]; then
  # Claude Code: main model, plus the aliases it uses for sub-tasks and /model,
  # so every request names the model the endpoint serves.
  export ANTHROPIC_MODEL="$LLM_MODEL" \
         ANTHROPIC_DEFAULT_OPUS_MODEL="$LLM_MODEL" \
         ANTHROPIC_DEFAULT_SONNET_MODEL="$LLM_MODEL" \
         ANTHROPIC_DEFAULT_HAIKU_MODEL="$LLM_MODEL" \
         ANTHROPIC_SMALL_FAST_MODEL="$LLM_MODEL" \
         CLAUDE_CODE_SUBAGENT_MODEL="$LLM_MODEL"
fi

node /usr/local/lib/sandbox-agent/agent-config.js

exec "$@"
