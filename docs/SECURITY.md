# Security: what is protected and what isn't

## 1. Goal

Run a coding agent that may be confused, prompt-injected or malicious so that it can only:
- read and change the folders listed in the config (only read, with `:ro`);
- connect to the endpoints listed in the config;
- use the CPU, memory and in-memory files of its own container.

It must not reach anything else on this machine, the LAN or the internet, must not leave
anything behind that runs later, and must not be able to change what your next run of
`sandbox.sh` does.

## 2. Trust boundaries

| Boundary | Enforced by |
|---|---|
| Agent ↔ host kernel | gVisor: the agent's system calls go to gVisor's user-space kernel, not the host's |
| Agent ↔ host files | Only the configured folders are mounted; the home is an in-memory tmpfs |
| Agent ↔ network | Internal Docker network with no route out and no host address; the only peers are the in relays |
| Endpoint ↔ endpoint | Each in relay forwards to exactly one `HOST:PORT`, fixed when the session starts (`HOST` is looked up on every connection, see section 5) |
| Session ↔ later sessions | Nothing persists: the home is discarded, and the relays and network are removed at exit |
| Session ↔ your next run | Nothing the next run reads (the config, the key file, sandbox-agent itself, the other folders) may be inside one of this config's writable folders; `sandbox.sh` refuses to start otherwise. Other configs' folders aren't known to it (section 5) |
| Config ↔ launcher | The config is parsed, never executed; every value is checked before use |

## 3. What the agent can and can't reach

| Target | Reachable? |
|---|---|
| Configured folders | yes (read-only with `:ro`) |
| Configured endpoints, as `NAME:PORT` | yes |
| Other ports on the relay addresses | no |
| Internet by IP or by name | no (no route; no DNS) |
| Host services, on `localhost`, `0.0.0.0` or the Docker bridge (`172.17.0.1`) | no, unless listed as an endpoint |
| Other configs' relays and agents | no (separate networks) |
| Other sessions of the same config | yes, they share a network (see section 5) |
| The relay sockets | no (the socket volume isn't mounted in the agent) |
| The host's IPv6 link-local address on the sandbox bridge | no (the network has no IPv6; no container on it has an IPv6 address) |
| The host's home folder, SSH keys, Docker socket | no, unless you list them as a folder |

## 4. Controls

| | agent | in relay | out relay |
|---|---|---|---|
| Runtime | gVisor (`runsc`) | runc | runc |
| User | `node` (uid 1000) | `nobody` | `nobody` |
| Linux capabilities | all dropped | all dropped | all dropped |
| `no-new-privileges` | yes | yes | yes |
| Root filesystem | writable (the agents need it) | read-only | read-only |
| Network | `sandbox` (internal) | `sandbox` only | host, but listens only on its unix socket |
| Host paths | the configured folders | none | none |
| Home | tmpfs, discarded at exit | | |
| Restart | no | no | no |

Other measures:
- **Images are never pulled.** All services use `pull_policy: never`. An image with the same name
  on a public registry can't be fetched by accident.
- **Strict input checks.** Endpoint hosts and ports become `socat` addresses, so they are checked
  in `sandbox.sh` and again in `relay.sh`. `localhost:9101,fork` is rejected. Folder paths with `:`,
  as written or after resolving symlinks, are rejected because Docker's `-v` would misread them.
- **A config's writable folders can't change its next run.** `sandbox.sh` refuses to start when
  the config, the key file, sandbox-agent's own folder or another folder is inside one of the
  config's writable folders, comparing paths both as written and with symlinks resolved
  (DESIGN.md section 2). A folder inside a `:ro` folder is allowed.
- **The home is mounted `noexec`**: programs placed there can't run.
- **The API key** never appears on a command line. It is read from `api_key_file`, passed through
  the environment, and stored only in the agent's in-memory home (Claude Code keeps its last 20
  characters there). It is visible to anything inside the sandbox (the agents need it) and to
  `docker inspect` (Docker group only).
- **gVisor binaries** are installed root-owned, so a process running as you can't replace what
  Docker executes as root.
- Claude Code telemetry and auto-update are off (`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`,
  `DISABLE_AUTOUPDATER`); opencode has `autoupdate: false` and `share: disabled`.

## 5. Known risks and limits

**Through the endpoints:**
- **Every endpoint is a way out.** The agent can send anything to a listed service, including data
  from your folders. A model server's management APIs (e.g. Ollama's `/api/pull` and `/api/push`,
  which accept arbitrary registry hosts) can carry data further. List only what the agent needs.
- **HTTPS endpoints behind a shared CDN open the rest of that CDN.** The relay connects to the
  address of `HOST`, but the agent chooses the TLS server name and HTTP `Host`. In testing,
  `www.iana.org` was reachable through the `example.com` endpoint with a valid certificate.
  Closing this needs a relay that checks the TLS server name; there isn't one.

**Inside the sandbox:**
- **Folders are fully exposed.** A prompt-injected agent can change or delete anything in a writable
  folder. Share a git checkout you can reset.
- **Code the agent writes can run later on the host.** Git hooks or config in a shared repository
  run when *you* use git there; the same goes for build scripts and editor settings. Never share a
  folder your host runs things from (`~/.docker`, `~/.local/bin`, shell configs, other tools'
  configs): only sandbox-agent's own files are protected by the check above.
- **Claude Code folder trust is pre-accepted** for `/workspace` and the folders in it. Project
  `.claude/` settings, hooks and MCP configs in a shared folder load without the usual prompt.
  They run inside the sandbox.
- **Project plugins run automatically** (`.pi/extensions`, `.opencode/plugin`, `.claude/`), with the
  agent's permissions inside the sandbox. Review projects you didn't write.

**Between sessions and on the host:**
- **Sessions of the same config share a network** and can reach each other's open ports. If a
  relay dies during a session, a session of the same config started later could be given its
  address and receive the first session's traffic to that endpoint (review finding F3).
- **Setuid files:** the agent can create setuid files owned by you in a writable folder (F7).
  They only matter if something on the host runs them.
- **No CPU, memory or connection limits** on the agent or the relays. Each relay starts one process
  per connection, without a cap.
- **The relays run under `runc`**, not gVisor. A bug in `socat` reachable from the agent would run
  on the host kernel, in an unprivileged read-only container that can reach only its socket or its
  target.
- **Folder checks don't judge what you share.** Symlinks are followed; only `/` and your home
  folder are refused. Listing `/etc` or a symlink to `~/.ssh` would be accepted (F2).
- **Configs and key files are only checked against their own config's folders.** If one config
  shares `~/work` writable and another config (or its key file) lives in `~/work/p2/`, the first
  project's agent can rewrite the second config, including its `folder` lines, and the second
  project's next run accepts it. Keep every config and key file outside every folder any config
  shares writable, e.g. all in `~/.config/sandbox-agent/`, and never share `~/.config`.
- **One symlink chain isn't detected:** a symlink outside the shared folders that points at a
  symlink inside a writable one, used in a folder, config or key path. The agent could repoint the
  inner symlink between runs. Don't point host symlinks into shared folders.
- **`/etc/resolv.conf` inside the sandbox** shows the host's search domains (not usable, since
  nothing resolves, but visible).
- **Docker group = root.** Anyone in the `docker` group can control this setup and the host.
- **uid 1000 is assumed.** The agent runs as uid 1000 so that its files belong to you. On a machine
  where your uid differs, its files belong to whoever has uid 1000 there.
- **Start/stop race:** when one session of a config exits just as another starts, the exiting one
  may remove the relays before the new one runs its agent. Usually the new session then fails;
  start it again. In the worst case (found by reading, not reproduced) `docker compose run`
  recreates the network, the new session keeps old addresses in `/etc/hosts`, and a later session's
  relays take them, so traffic and the key meant for one endpoint reach another endpoint of the
  same config.
- **Endpoint names are looked up on every connection.** Whoever controls the DNS of an internet
  endpoint's name can point it at another address, including `127.0.0.1` or a LAN host, on the
  same port.
- **A `kill` of `sandbox.sh` doesn't end the session.** Bash holds the signal until the agent's
  command ends; the agent keeps running until then. Exiting the agent, Ctrl-C and closing the
  terminal do end it. `kill -9` leaves the containers running (MAINTENANCE.md).
- **IPv6:** the host has an IPv6 link-local address on each sandbox bridge. It is unreachable only
  because the network has no IPv6; don't enable IPv6 on it. `tests/isolation.sh` has no IPv6 probe.
- **gVisor's download** was checked against a sha512 hosted next to it. That shows integrity, not who
  published it. `install-runtime.sh` doesn't re-check it.
- **Agent versions float** (`latest` at build time) unless pinned with build arguments.

## 6. Earlier review findings

An adversarial review of the first version found these. Status in this version:

| Finding | Severity | Status now |
|---|---|---|
| F1 every session shared one writable home, so a hostile agent could plant code (`.bashrc`, git `core.fsmonitor`, Claude hooks) that ran in later sessions on other projects | High | **fixed**: nothing persists; every session starts with an empty in-memory home |
| F2 folder checks follow symlinks and refuse only `/` and `~` (`/etc`, `/home`, `/run` with `docker.sock`, a symlink to `~/.ssh` were accepted) | Medium | open (the agent-driven variant, R2 below, is fixed) |
| F3 with the gateway down, a new agent container could be given the gateway's fixed IP and pose as the model server | Medium | **reduced**: relays get their addresses before the agent starts, and each config has its own network. If a relay dies mid-session, another session *of the same config* could still be given its address |
| F4 sessions running at the same time can reach each other | Medium | **partly**: different configs are on separate networks; sessions of the same config still share one |
| F5 no memory, CPU or process limits; one relay process per connection with no cap | Medium | open |
| F6 the self-test still passed with the `inhibit_ipv4` fix removed | Medium | **fixed**: `tests/isolation.sh` fails when anything answers at the network's `.1` address, including a refused connection, so it no longer depends on a host service listening there. With `inhibit_ipv4` removed it fails on ports 22, 80 and 443, though only 22 has a listener (tested) |
| F7 the agent can create setuid files owned by you in a shared folder | Low | open |
| F8 git commands on the host run config the agent planted in a checkout (hooks, fsmonitor, pager) | Low | open (section 5) |
| F9 a model id with `"` broke the agents' JSON configs | Low | **fixed**: configs are written with `JSON.stringify` |
| F10 ports above 65535 were accepted | Low | **fixed**: 1–65535 |
| F11 the installer doesn't re-check the binaries against the checksum | Low | open |
| F12 host search domains visible in `resolv.conf`; a sixth simultaneous session ran out of addresses; outdated docs | Info | `resolv.conf` open; addresses now come from a Docker-chosen subnet per config; docs rewritten |

A second adversarial review, of the config-file version (2026-12-03), found these. Every "fixed"
item was reproduced before the fix and checked after it (TESTING.md):

| Finding | Severity | Status now |
|---|---|---|
| R1 a config inside a folder it shares: the agent edits it, and the next run gets any host folder, any endpoint, `runtime = runc`, or any host file's first line as the key. The same for a shared folder that contains sandbox-agent (host code execution on the next run) | High | **fixed** for the config's own folders: refused (section 4). A config inside a folder that *another* config shares writable is not detected (section 5) |
| R2 the agent replaces a folder listed inside another writable folder with a symlink; the next run mounts the symlink's target | Medium | **fixed**: folders inside writable folders are refused |
| R3 `:ro` not read-only when the folder is inside a writable one | Medium | **fixed**: same check |
| R4 `tests/isolation.sh` passed under `runc` (only a WARN) and probed `.1` only for listeners | Medium | **fixed**: FAIL without gVisor; any answer at `.1` fails |
| R5 a `:` behind a symlink reached Docker's `-v` and mounted a chosen host path at a chosen container path | Low | **fixed**: the resolved path is checked too |
| R6 a `kill` of `sandbox.sh` doesn't end the session | Low | open (section 5) |
| R7 a relay ends a connection 0.5 s after the client half-closes | Low | open (not a security issue; DESIGN.md section 4) |
| R8 the host has an IPv6 link-local address on each sandbox bridge | Info | open, unreachable (section 5) |
| R9 endpoint names are looked up on every connection | Info | open (section 5) |
| R10 the start/stop race can send one endpoint's traffic to another | Info | open (section 5; found by reading) |
