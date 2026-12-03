# Design: how sandbox-agent works

## 1. The parts

| Part | Where | What it is |
|---|---|---|
| Launcher | `sandbox.sh` | Bash script. Reads the config, starts the containers, runs the agent, cleans up |
| Config | `sandbox.conf` (or any file given with `-c`) | `key = value` lines: folders, endpoints, model, key file, runtime |
| Agent container | `compose.yaml` service `agent`, image from `agent/` | Claude Code, opencode and Pi; runs under **gVisor** |
| In relay | `compose.yaml` template `relay-in`, image from `relay/` | One per endpoint, inside the sandbox network: TCP `NAME:PORT` → unix socket |
| Out relay | `compose.yaml` template `relay-out`, same image | One per endpoint, in the host's network: unix socket → `HOST:PORT` |

Docker Compose runs the containers. `sandbox.sh` doesn't define any container settings itself. It
copies the two relay templates once per endpoint and fills in only the endpoint's values.

```
 config line:  endpoint = llm localhost:8081

 ┌ agent (gVisor) ─────────┐    ┌ ep1-llm-in (runc) ──┐         ┌ ep1-llm-out (runc) ───┐
 │ http://llm:8081  ───────┼───►│ socat               │  unix   │ socat                 │──► localhost:8081
 │ /etc/hosts:             │TCP │ TCP-LISTEN:8081  ───┼────────►│ UNIX-LISTEN:ep1.sock  │ TCP  (this machine)
 │   llm -> 172.x.x.x      │    │ network: sandbox    │ socket  │ network: host         │
 └─────────────────────────┘    └─────────────────────┘ (volume)└───────────────────────┘
   network: sandbox (internal, the host has no IPv4 address on it)
```

## 2. What happens in a run

`sandbox.sh` is written as one function per step; `main` at the bottom calls them in this order.

| # | Function | What it does |
|---|---|---|
| 1 | `parse_args` | Takes `-c CONFIG` (default `sandbox.conf` next to the script); the rest is the command |
| 2 | `read_config` | Reads the file line by line with a regular expression. Nothing in it is executed (no `source`). Unknown keys, malformed lines and repeated single-value keys stop the run |
| 3 | `check_folders` | Resolves each folder to an absolute path (must exist; not `/` or `~`; no `:`, as written or after resolving symlinks; no duplicates). Decides where it appears: `/workspace` for one folder, `/workspace/<name>` for several. Builds the `-v` options |
| 4 | `check_endpoints` | Checks each `NAME HOST:PORT`: name is a lowercase hostname, not `localhost`, unique; host is letters, digits, `.`, `-`; port 1–65535 |
| 5 | `check_model_and_key` | `model_url` must name an endpoint and its port. Reads the API key's first line from `api_key_file`. `runtime` is `runsc` or `runc` |
| 6 | `check_writable_folders` | Refuses to start when anything the next run reads is inside one of this config's writable folders: another folder, the config, the key file, or sandbox-agent's own folder. Each path is compared as written and with symlinks resolved (below) |
| 7 | `build_images` | Builds `sandbox-agent:latest` and `sandbox-agent-relay:latest` if missing (never pulled: `pull_policy: never`) |
| 8 | `prepare_project` | Names the Compose project `sbx-<config name>-<hash of config path and endpoints>`, makes a temporary folder, registers `cleanup` for exit |
| 9 | `start_relays` | Writes `relays.yaml` (below), runs `docker compose up -d` for those services, checks they are running, reads each in relay's IP address |
| 10 | `write_agent_file` | Writes `agent.yaml`: the endpoint names as `extra_hosts`, and an in-memory `/workspace` unless there is exactly one folder |
| 11 | `print_summary` | Prints the banner: config, folders, endpoints, model, key file, home |
| 12 | `run_agent` | `docker compose run --rm` the agent with the folders and the command; returns its exit code |
| — | `cleanup` | On any exit: removes this session's agent container, then the project's relays, network and socket volume if no other session of it is running; deletes the temporary folder |

### Why writable folders are checked
The agent can change anything in a writable folder, including replacing a subfolder with a
symlink, and the next run reads several paths from the host:

| If this were inside a writable folder | the agent could, for the next run |
|---|---|
| the config | add folders and endpoints, set `runtime = runc`, point `api_key_file` at any host file |
| the key file | replace it with a symlink to another host file, whose first line becomes `LLM_API_KEY` |
| another folder | replace it with a symlink to any host folder; or write to it through the outer folder even when it is `:ro` |
| sandbox-agent itself | change `sandbox.sh` or `compose.yaml`, which run on the host |

A path counts as inside a folder when it is in or below it, comparing the path as written (made
absolute with `realpath -s`, symlinks not followed) and as resolved (`realpath -e`), against both
forms of the folder. The as-written form catches a path that passes through a symlink inside the
folder (`folder = A` and `folder = A/link/data`); the resolved form catches a symlink elsewhere
that leads into it. Not caught: a symlink outside the folders that points at a symlink inside one.
Folders inside a `:ro` folder are allowed, since the agent can't change the `:ro` one. The check
knows only this config's folders, not what other configs share (SECURITY.md section 5).

### The generated files
For `endpoint = llm localhost:8081` and two folders, a session generates exactly this (in a
temporary folder, deleted at exit):

```yaml
# relays.yaml
services:
  ep1-llm-out:
    extends: {file: '/path/to/sandbox-agent/compose.yaml', service: relay-out}
    profiles: !reset []
    command: ["relay.sh", "out", "ep1", "localhost:8081"]
  ep1-llm-in:
    extends: {file: '/path/to/sandbox-agent/compose.yaml', service: relay-in}
    profiles: !reset []
    command: ["relay.sh", "in", "ep1", "8081"]
```
```yaml
# agent.yaml
services:
  agent:
    extra_hosts:
      - "llm:172.26.0.2"
    volumes:
      - type: tmpfs
        target: /workspace
        tmpfs:
          mode: 01777
```
`extends` copies every setting of the template; `profiles: !reset []` lets the copy start (the
templates are in profile `template`, so they never start themselves). This needs Docker Compose
2.24 or newer.

## 3. Network and names

The agent is attached to one network per project, `sbx-…_sandbox`:

| Setting (compose.yaml) | Effect |
|---|---|
| `internal: true` | No NAT and no default route: nothing gets out to the internet or the LAN |
| `com.docker.network.bridge.inhibit_ipv4: "true"` | The host gets **no IPv4 address** on this network, so the agent can't reach services the host runs on `0.0.0.0`. The host still gets an IPv6 link-local address (`fe80::…`) on the bridge, but the network has no IPv6, so no container on it has an IPv6 address to reach it from |
| `extra_hosts` (from `agent.yaml`) | Each endpoint `NAME` resolves to its in relay's address |

**Why `/etc/hosts` instead of DNS:** Docker's built-in DNS server (`127.0.0.11`) depends on a
firewall redirect inside the container's network namespace. gVisor has its own network stack and
never sees that redirect, so no name would resolve. The agent therefore resolves only the names in
`/etc/hosts`. External names don't resolve at all, which also rules out tunnelling data over DNS.

## 4. The relays

`relay/relay.sh` is the only program between the agent and anything outside. It checks its
arguments strictly (they become `socat` addresses) and runs one `socat`:

| Role | Command | Listens on | Connects to |
|---|---|---|---|
| in (`relay-in`) | `relay.sh in ep1 8081` | TCP port 8081 on the sandbox network | `/sock/ep1.sock` |
| out (`relay-out`) | `relay.sh out ep1 localhost:8081` | `/sock/ep1.sock` only, no TCP port | `localhost:8081`, resolved and reached from the host |

- **Why two halves:** a service bound to `127.0.0.1` on the host can only be reached from the host's
  own network namespace. The out relay must be there, but the agent must not be. The unix socket
  joins them without opening any TCP port on the host.
- **Why one pair per endpoint:** each in relay has its own address, so two endpoints can use the same
  port (two HTTPS sites on 443) under different names.
- The socket volume `sock` is mounted only in the relays, never in the agent.
- `HOST` is resolved by the out relay on the host, with the host's DNS, **on every connection**.
  Internet endpoints work the same way as local ones; TLS stays end to end between agent and site.
  Whoever controls the DNS of an endpoint's name can point it elsewhere (same port).
- The in relay may listen on ports below 1024 (`net.ipv4.ip_unprivileged_port_start=0` in its own
  network namespace) while running as `nobody`.
- Relays have no restart policy. A relay that dies leaves its endpoint visibly broken instead of
  coming back on a new address that the agent's `/etc/hosts` doesn't know.
- Known limit: when a client closes its sending side and then waits for the reply, `socat` ends
  the connection 0.5 s later (its default `-t`). Normal HTTP clients don't do this.

## 5. gVisor

gVisor (`runsc`) is an OCI runtime that runs a container on its own user-space kernel, the
**Sentry**, which implements Linux system calls itself. A kernel exploit in the agent hits the
Sentry, not the host kernel. Files reach the sandbox through a separate **gofer** process; shared
folders show up inside as `9p` mounts.

- Only the **agent** runs under gVisor. The relays use Docker's normal runtime (`runc`). The out
  relay has to be in the host network namespace, and gVisor doesn't share unix sockets with other
  containers by default. Both relays are small, read-only, unprivileged `socat` processes.
- `install-runtime.sh` (run once as root) copies the release files from `gvisor/` to root-owned
  `/usr/local/lib/gvisor` and registers `runsc` in `/etc/docker/daemon.json`. If `runsc` isn't
  registered, Docker refuses to start the agent rather than falling back to `runc`.

## 6. What happens when the agent starts

`agent/entrypoint.sh` runs before every command in the sandbox:
1. Exports the key as `LLM_API_KEY`, `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` (`none` without a key).
2. If `model_url` is set: `ANTHROPIC_BASE_URL` = `model_url`, `OPENAI_BASE_URL` = `model_url/v1`
   (also `LLM_ENDPOINT`, `OLLAMA_HOST`).
3. If `model` is set: Claude Code's model variables (`ANTHROPIC_MODEL` and its aliases).
4. Runs `agent/agent-config.js`, which writes into the empty in-memory home:

| File | Content |
|---|---|
| `~/.claude.json` | Onboarding done; key approved (its last 20 characters, as Claude Code stores it); `/workspace` and each folder in it trusted |
| `~/.config/opencode/opencode.json` | `autoupdate: false`, `share: disabled`; with model: provider `local` = `model_url/v1`, key from `{env:LLM_API_KEY}`, default model |
| `~/.pi/agent/models.json`, `settings.json` | With model: provider `local` = `model_url/v1`, key from env var `LLM_API_KEY`, default model |

The home is a tmpfs mounted `noexec`: programs copied or downloaded there can't run. Programs in a
shared folder can.

Claude Code needs `~/.claude.json`. With an empty home it shows its onboarding on every start, which
tries to reach `api.anthropic.com` and stops there.

**opencode starts slowly** (15–20 s from the banner): container start under gVisor, then several
seconds of its own initialisation, including a download of `models.dev` that is blocked.
Turning that download off (`OPENCODE_DISABLE_MODELS_FETCH=1`) didn't measurably shorten the start
in 1.19.6, so it isn't set.

## 7. Projects, sessions and cleanup

- **One Compose project per config file and endpoint list.** Different configs get separate relays and
  networks. Editing a config's endpoints gives the next session a new project; an open session keeps
  its own.
- **Sessions on the same config share the relays.** `docker compose up -d` leaves running relays
  untouched when nothing changed.
- **Cleanup** runs on every exit: the agent ending, Ctrl-C, or a closed terminal. It first removes this
  session's agent container (named `<project>-agent-<pid>`), then the relays, network and socket
  volume if no other agent of the project is running. A `kill` of `sandbox.sh` alone is held by bash
  until `docker compose run` returns, so cleanup only runs once the agent's command ends; `kill -9`
  skips cleanup (MAINTENANCE.md: clean up after a crash).
- **Nothing persists:** the agent's home is a tmpfs created empty for each session.

## 8. Files

| File | Purpose |
|---|---|
| `sandbox.sh` | The launcher (section 2) |
| `sandbox.conf` | Default config, documented; copy it per project |
| `compose.yaml` | The agent service, the two relay templates, the network, the socket volume |
| `relay/relay.sh` | `relay.sh in ID PORT` / `relay.sh out ID HOST:PORT` |
| `relay/Dockerfile` | `alpine` + `socat`, user `nobody` |
| `agent/Dockerfile` | `node:22-bookworm-slim` + git, ripgrep, curl, fd + the three agents; user `node` (uid 1000) |
| `agent/entrypoint.sh` | Key, base URLs and model variables; runs `agent-config.js` |
| `agent/agent-config.js` | Writes the agents' settings (section 6) |
| `tests/isolation.sh` | Runs checks inside a sandbox (see TESTING.md) |
| `tests/config-validation.sh` | Feeds bad configs to `sandbox.sh` (see TESTING.md) |
| `install-runtime.sh` | One-time root step: install and register gVisor |
| `gvisor/` | gVisor release files as downloaded, and their sha512 (not in git; README, Quick start) |
| `workspace/` | Empty folder used by the default `sandbox.conf` (only `.gitkeep` is in git) |
| `.backup/` | Earlier versions' files, from before git; local only (see MAINTENANCE.md) |
