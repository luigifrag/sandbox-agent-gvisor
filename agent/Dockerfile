FROM node:22-bookworm-slim

# Basic tooling the agents expect. No credentials or host config are baked in.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates curl ripgrep procps less \
 && rm -rf /var/lib/apt/lists/*

# The three agents. Default is the latest release; pin with --build-arg X_VERSION=...
ARG CLAUDE_CODE_VERSION=latest
ARG OPENCODE_VERSION=latest
ARG PI_VERSION=latest
RUN npm install -g \
      "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
      "opencode-ai@${OPENCODE_VERSION}" \
      "@mariozechner/pi-coding-agent@${PI_VERSION}" \
 && npm cache clean --force

# fd: Pi looks for it on every start and otherwise tries to download it (no
# internet here). Kept after the agent layer so adding it doesn't rebuild that layer.
RUN apt-get update \
 && apt-get install -y --no-install-recommends fd-find \
 && ln -s /usr/bin/fdfind /usr/local/bin/fd \
 && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY agent-config.js /usr/local/lib/sandbox-agent/agent-config.js

# Run as the image's unprivileged "node" user (uid 1000, matches the host user
# so files written to /workspace keep normal ownership).
USER node
WORKDIR /workspace

# Model endpoints are not baked in: entrypoint.sh sets them from the config's
# model_url on every start.
ENV CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
    DISABLE_AUTOUPDATER=1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["bash"]
