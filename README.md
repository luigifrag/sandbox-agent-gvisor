# sandbox-agent

**What it is:** a launcher that runs a coding agent (**Claude Code**, **opencode** or **Pi**) inside
a container isolated by **gVisor**. One config file says which host folders the agent sees and
which network services it may reach. Everything else is out of reach, and nothing persists: when the
session ends, the agent's home (configs, history, plugins) is gone.

**Why:** coding agents run commands and read files on their own, and can be steered by text they
read. This puts a kernel boundary (gVisor) and a network allowlist between the agent and your
machine, while still letting it use your local model server and your project folders.

```
 host                                                     sandbox (gVisor)
 ─────────────────────────────────────────────            ─────────────────────────
 localhost:8081 (vLLM)      ◄─┐                            agent: claude / opencode / pi
 localhost:9876 (Burp MCP)  ◄─┼── one pair of relays ◄──── reaches llm:8081, burp:9876 ...
 api.example.com:443        ◄─┘   per endpoint             sees /workspace = your folders
                                                           no internet, no DNS, no host ports
```

## Documentation

| Read | For |
|---|---|
| this README | what it is, how to use it, configuration |
| [docs/DESIGN.md](docs/DESIGN.md) | how it works: the steps of a run, the network, the relays, every file |
| [docs/SECURITY.md](docs/SECURITY.md) | what is protected, what the agent can still do, known risks |
| [docs/TESTING.md](docs/TESTING.md) | the tests, how to run them, results, what isn't tested |
| [docs/MAINTENANCE.md](docs/MAINTENANCE.md) | updates, cleanup, the previous version, rollback, uninstall |

**Reviewing the code**, in this order (about 950 lines in total):
1. [sandbox.conf](sandbox.conf): what a user configures.
2. [sandbox.sh](sandbox.sh): the header lists the steps of a run; `main` at the bottom calls them.
3. [compose.yaml](compose.yaml): every container and all of its security settings.
4. [relay/relay.sh](relay/relay.sh): the only program between the agent and the outside.
5. [agent/](agent/Dockerfile): the image, and what runs at its start (`entrypoint.sh`, `agent-config.js`).
6. [tests/](tests/isolation.sh): the two test scripts.

---

## Prerequisites

- Linux on x86_64 (the files in `gvisor/` are x86_64 builds of gVisor).
- Docker, with Docker Compose 2.24 or newer.
- Root once, for `install-runtime.sh`.
- Your user has uid 1000 (`id -u`). The agent runs as uid 1000; with another uid it can't write to
  your folders. Change the user in `agent/Dockerfile` in that case.

## Quick start

```bash
# one time: register gVisor with Docker (already done on this machine)
sudo ./install-runtime.sh

# edit sandbox.conf, or make one config per project, then:
./sandbox.sh pi                                            # or claude / opencode; no command = bash
./sandbox.sh -c ~/.config/sandbox-agent/proj.conf opencode # another config
tests/isolation.sh -c ~/.config/sandbox-agent/proj.conf    # check: no FAIL lines
```

`sandbox.sh` builds its two images on first use. Start the services you list (for example the
model server) on the host first; they can stay bound to `127.0.0.1`.

---

## Configuration

```
./sandbox.sh [-c CONFIG] [--] [command [args...]]
```

Everything is set in the config file. The command line only picks the file (default:
`sandbox.conf` next to the script) and the command to run in the sandbox (default: `bash`).

One `key = value` per line; lines starting with `#` are comments (not after a value). Relative
paths are relative to the config file; `~` is your home directory. Unknown keys, malformed lines and
single-value keys given twice are errors.

**Keep configs and key files outside every folder that any config shares writable.** An agent
that can write to a config could add folders and endpoints or switch off gVisor for the next run.
`sandbox.sh` refuses to start when the config, the key file or sandbox-agent itself is inside one
of *this* config's writable folders, but it doesn't know what your other configs share. Keep all
configs and key files in `~/.config/sandbox-agent/`, and never share `~/.config` in any config.

| Key | Repeat | Meaning |
|---|---|---|
| `folder = PATH[:ro]` | yes | Host folder the agent sees. `:ro` makes it read-only |
| `endpoint = NAME HOST:PORT` | yes | Service the agent may reach, as `NAME:PORT` inside the sandbox |
| `model_url = http(s)://NAME:PORT` | no | The model server: one of the endpoints, without `/v1` |
| `model = ID` | no | Model id; the default model of all three agents |
| `api_key_file = PATH` | no | File whose first line is the API key |
| `runtime = runsc\|runc` | no | `runsc` = gVisor (default); `runc` = plain Docker, for debugging only |

```ini
# example: ~/.config/sandbox-agent/proj.conf
folder = ~/work/proj
folder = ~/docs/specs:ro

endpoint = llm localhost:8081
endpoint = burp localhost:9876
endpoint = api.example.com api.example.com:443

model_url = http://llm:8081
model = qwen3.8-flash-next
api_key_file = ~/.config/sandbox-agent/llm.key
```

### Folders
- The **only** host folders the agent sees (besides the `/etc/hosts`, `/etc/hostname` and
  `/etc/resolv.conf` Docker gives every container). Nothing is copied: changes appear on the
  host at once.
- **One folder** is `/workspace` itself, the agent's working directory.
- **Several folders** sit side by side under an in-memory `/workspace`:
  ```
  folder = ~/Downloads                  /workspace/            <- agent starts here (in memory)
  folder = ~/work/x/capsule      =>     ├── Downloads/         = ~/Downloads
                                        └── capsule/           = ~/work/x/capsule
  ```
  Names are the folders' own names (characters other than letters, digits, `.`, `_`, `-` become
  `_`; a second `docs` becomes `docs-2`). Files written directly in `/workspace` are lost at exit.
- **No folder:** `/workspace` is an empty in-memory folder.
- Folders must exist. `/`, your home directory, duplicates and paths containing `:` (also behind
  a symlink) are refused.
- **No folder may be inside a writable folder.** The agent could replace it with a symlink to any
  host folder for the next run, or write to it through the outer folder even when it is `:ro`.
  `folder = ~/work` with `folder = ~/work/specs:ro` is refused; `folder = ~/work:ro` with
  `folder = ~/work/proj` is fine. Paths are checked both as written and with symlinks resolved.
- Don't list folders holding secrets (`~/.ssh`, cloud credentials) or anything your host runs
  (`~/.docker`, `~/.local/bin`, shell configs): other paths aren't refused, and symlinks are
  followed.

### Endpoints
- `HOST:PORT` is the service **as this machine reaches it**: `localhost:8081`, a LAN address, or an
  internet host such as `api.example.com:443`.
- `NAME` is the hostname the agent uses for it, **on the same port**: `endpoint = burp
  localhost:9876` is `http://burp:9876` inside. Lowercase letters, digits, `-`, `.`; not `localhost`.
- **HTTPS sites:** use the site's real hostname as `NAME` so its certificate matches. TLS runs end
  to end; the relays only pass bytes. Mind the CDN caveat in [SECURITY.md](docs/SECURITY.md).
- Nothing else resolves or connects. No `endpoint` lines means fully offline.
  `echo $SANDBOX_ENDPOINTS` inside lists what is reachable.

### Model and API key
- `model_url` must use an endpoint's `NAME` and port. Claude Code calls `model_url/v1/messages`
  (Anthropic API; the server must support it), opencode and Pi `model_url/v1/chat/completions`.
  Without `model_url` the agents keep their own defaults (e.g. `api.anthropic.com`, which would
  then have to be an endpoint).
- `model` becomes every agent's default model. `model_url` without `model`: opencode and Pi start
  with no model configured.
- The key is read from `api_key_file` and given to the agents as environment variables, never on a
  command line. Never put the key itself in the config file. Without a key the agents send `none`.

---

## Everyday use

The banner shows what the session will see before it starts:
```
sandbox: config /home/you/.config/sandbox-agent/proj.conf (project sbx-proj-1a2b3c4d, runtime runsc)
  folder    /home/you/work/proj -> /workspace
  endpoint  llm:8081 -> localhost:8081
  model     qwen3.8-flash-next at http://llm:8081
  api key   /home/you/.config/sandbox-agent/llm.key
  home      in memory: everything in it is lost when the session ends
```
`sandbox.sh` returns the command's exit code, so it works in scripts.

- **Nothing persists.** Agent history, `pi install`ed packages and global plugins are gone at exit.
  Keep plugins in the project folder: `<project>/.pi/extensions/`, `<project>/.opencode/plugin/`,
  `<project>/.claude/` (or `pi install -l`). With several folders, start the agent inside the project
  to load them: `./sandbox.sh -- bash -c 'cd /workspace/proj && pi'`.
- **Plugins that download at start** (npm or git sources) only work if those hosts are endpoints.
  opencode tries `npm install` for npm plugins, logs the failure and carries on.
- **A Claude Code plugin is not a Pi package.** Pi can load the skills of one if you install the
  plugin's own folder (the one containing `skills/`), but not its hooks, `bin/` commands or settings.
- **Claude Code starts without its first-run screens**, and your folders are pre-trusted (see
  [SECURITY.md](docs/SECURITY.md)).
- **Several projects at once:** each config has its own relays and network. Sessions on the same
  config share them; when the last one exits, they are removed.
- **Programs can't run from the home folder** (it is mounted `noexec`). Programs in a shared folder
  can. JavaScript plugins are unaffected, since `node` loads them.
- **Ending a session:** exit the agent, press Ctrl-C, or close the terminal. A `kill` of `sandbox.sh`
  alone waits until the agent's command ends; stop the agent container instead
  (`docker rm -f <name>`, the name from `docker ps --filter name=sbx-`).
- **opencode needs 15–20 seconds to start.** That's expected here (see [DESIGN.md](docs/DESIGN.md)).

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `error: <config>:N: …` | Line N of the config is wrong; the message says what is expected |
| `error: … is inside the writable folder …` | Move the config or key file out of the shared folders, or don't share a folder inside another writable one (see Folders) |
| `unknown or invalid runtime name: runsc` | gVisor isn't registered: `sudo ./install-runtime.sh`, or set `runtime = runc` |
| Every request fails with `401` | No or wrong key: set `api_key_file`; the banner shows the file used |
| `info NAME:PORT: no HTTP answer` in `tests/isolation.sh` | The service isn't running at that `HOST:PORT` (or doesn't speak HTTP); check on the host, e.g. `curl localhost:8081/v1/models` |
| `relay … is not running` | A relay failed to start: `docker compose -p <project> logs` |
| Agent hangs or retries | The server returns errors, or `model` isn't what it serves (`curl …/v1/models`) |
| Claude Code errors on every request | The server doesn't speak the Anthropic Messages API |
| A name doesn't resolve inside | Only endpoint `NAME`s resolve (`cat /etc/hosts`) |
| TLS certificate error | `NAME` isn't the site's real hostname |
| `uname -r` shows the host kernel; `tests/isolation.sh` fails | `runtime = runc` in the config |
# sandbox-agent-gvisor
# sandbox-agent-gvisor
# sandbox-agent-gvisor
