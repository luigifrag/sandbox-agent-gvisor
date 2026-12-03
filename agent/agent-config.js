// Writes the agent configs into the home on every start. The home is always an
// empty in-memory folder (nothing persists), so the files are written from scratch.
// Env from entrypoint.sh: LLM_MODEL, OPENAI_BASE_URL (set when model_url is),
// LLM_API_KEY. JSON is written with JSON.stringify, so any model id is quoted safely.
const fs = require('fs');
const path = require('path');

const home = process.env.HOME;
const model = process.env.LLM_MODEL || '';
const baseURL = process.env.OPENAI_BASE_URL || '';
const key = process.env.LLM_API_KEY || 'none';

function write(file, obj) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, JSON.stringify(obj, null, 2) + '\n', { mode: 0o600 });
}

// Claude Code. With an empty home it would show its first-run screens on every
// start: the onboarding, which needs api.anthropic.com (blocked, so it stops
// there), the "use this API key?" prompt, and the folder trust prompt. The
// shared folders are pre-trusted: the sandbox is the boundary here. Approving the
// key stores its last 20 characters in this in-memory file, as Claude Code does.
const trusted = ['/workspace'];
try {
  for (const d of fs.readdirSync('/workspace', { withFileTypes: true })) {
    if (d.isDirectory()) trusted.push(`/workspace/${d.name}`);
  }
} catch (e) { /* no /workspace: nothing else to trust */ }
write(`${home}/.claude.json`, {
  hasCompletedOnboarding: true,
  customApiKeyResponses: { approved: [key.slice(-20)], rejected: [] },
  projects: Object.fromEntries(trusted.map(p => [p, { hasTrustDialogAccepted: true }])),
});

// opencode: ~/.config/opencode/opencode.json. Provider "local" = model_url.
const oc = { $schema: 'https://opencode.ai/config.json', autoupdate: false, share: 'disabled' };
if (baseURL && model) {
  oc.provider = {
    local: {
      npm: '@ai-sdk/openai-compatible',
      name: 'Local (sandbox endpoint)',
      options: { baseURL, apiKey: '{env:LLM_API_KEY}' },
      models: { [model]: { name: model } },
    },
  };
  oc.model = `local/${model}`;
}
write(`${home}/.config/opencode/opencode.json`, oc);

// Pi: ~/.pi/agent/models.json and settings.json. Provider "local" = model_url.
if (baseURL && model) {
  write(`${home}/.pi/agent/models.json`, {
    providers: {
      local: {
        baseUrl: baseURL,
        api: 'openai-completions',
        apiKey: 'LLM_API_KEY', // the name of the env var holding the key, not the key
        compat: { supportsDeveloperRole: false, supportsReasoningEffort: false },
        models: [{ id: model }],
      },
    },
  });
  write(`${home}/.pi/agent/settings.json`, { defaultProvider: 'local', defaultModel: model });
}
