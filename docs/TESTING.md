# Testing

## 1. Automated tests

| Script | Needs | Checks |
|---|---|---|
| `tests/config-validation.sh` | Docker with gVisor, for the last case only (all other cases stop before any container starts) | 31 bad configs and options are rejected with the right error: unknown keys, malformed lines, repeated keys, missing or duplicate folders, `:` in paths (also behind a symlink), `~`, bad endpoint names (casing, IP, `localhost`, duplicates), port 99999, `socat` option injection (`localhost:9101,fork`), `model_url` mismatches, unknown runtime, missing, empty or spaced key files, the removed `-w` option; and everything inside a writable folder: the config, the key file, a copy of the launcher, a writable or `:ro` folder, a folder reached through a symlink inside it, a symlink leading into it. The last case runs a short offline session to check that a writable folder inside a `:ro` one is still allowed |
| `tests/isolation.sh [-c CONFIG]` | nothing (services that are down only change the `info` lines) | From inside a sandbox built from CONFIG: the gVisor kernel (FAIL under `runc`); every endpoint's relay reachable (plus, for information, whether the service behind it answers HTTP); port 22 closed on every relay; internet by IP, the Docker host (`172.17.0.1`) and external DNS blocked; nothing answers at the network's `.1` address (where the host would be), not even with a refused connection, unless `.1` is this agent or a relay |

Both print one line per check and exit non-zero on any failure.

```bash
tests/config-validation.sh
tests/isolation.sh                 # default sandbox.conf
tests/isolation.sh -c my.conf
```

**The isolation test was checked against a known break.** With `inhibit_ipv4` removed from a copy
of `compose.yaml`, the host gets the network's `.1` address. The test reported `FAIL 172.26.0.1:22
answers`, and the same for ports 80 and 443, where the host has no listener (it refuses the
connection, which proves it is there), and exited 1. The real project passes. Without the host,
Docker gives `.1` to the first container on the network, a relay or, with no endpoints, the agent;
the test says so and skips that probe. Under gVisor a free address gives "No route to host" after
3 s, which the test counts as nobody there.

## 2. Results

### 2026-12-03, after the second review's fixes
Same machine and versions as below.

| Check | Result |
|---|---|
| `tests/config-validation.sh` | 32/32 passed |
| The same test against the version before the fixes (from `.backup/`) | the 8 new refusal cases fail there, as expected: the attacks worked |
| The reviewer's attacks, reproduced on the version before the fixes with decoy folders | config edited by the agent: next run used `runc`, mounted a decoy `.ssh`, loaded a decoy token as the key. Symlink swap: next run mounted the decoy. `:ro` folder written through its writable parent |
| `tests/isolation.sh`, four endpoints (one stand-in up, one down, `example.com`, `example.org`), three runs | passed; `.1` was a relay each time |
| `tests/isolation.sh`, no endpoints | passed; `.1` was the agent |
| `tests/isolation.sh`, `runtime = runc` | FAIL, exit 1 |
| `tests/isolation.sh` on a copy without `inhibit_ipv4` | FAIL on `.1` ports 22, 80, 443, exit 1 |
| Default `sandbox.conf`: `./sandbox.sh -- true` | accepted, exit 0 |
| Home folder `noexec` | a program copied to `~` fails with "Permission denied"; in a shared folder it runs |
| Leftovers after all runs | no `sbx-` containers, networks or volumes |

`run_agent` and the containers' settings didn't change, so the interactive and lifecycle checks
below weren't repeated.

### 2026-12-02

Run on the code of that day, before the second review's fixes, unless marked otherwise.
Ubuntu 22.04, Docker 28.5.1, Compose 2.40.0, gVisor release-20261123.2; Claude Code 2.1.334,
opencode 1.19.6, Pi 0.73.1. The test config had two folders (one `:ro`), two stand-in HTTP services
on host ports 9101/9102 bound to `127.0.0.1`, and `example.com:443` and `example.org:443` as
internet endpoints.

**Automated:** `tests/config-validation.sh` 23/23 passed; `tests/isolation.sh` passed three times
in a row on the four-endpoint config (one stand-in running, one stopped).

**Checked by hand** (commands run through `./sandbox.sh -c <config> -- bash -c '…'`, or on the host):

| Area | Check | Result |
|---|---|---|
| Network | `curl https://example.com/`, `https://example.org/` (both on 443) | 200, certificates valid |
| | A site that isn't an endpoint (`https://www.iana.org/`) | fails: no DNS, no route |
| | `www.iana.org` forced to the `example.com` relay (`curl --resolve`) | **200**: same CDN (see SECURITY.md) |
| | Host bridge address during a session (`ip -4 addr show br-…` on the host) | none |
| | New TCP listeners on the host during a session (`ss -ltn` before and during) | none |
| Containers | `docker inspect` of agent and relays | agent: runsc, `node`, all caps dropped, no-new-privileges; relays: runc, `nobody`, read-only, all caps dropped, no-new-privileges, no restart; sysctl only on in relays; agent has no `/sock` |
| Folders | two folders, one `:ro` | `/workspace` tmpfs; `A` writable (files owned by your user on the host); `docs` read-only |
| | one `:ro` folder | `/workspace` is the folder, read-only |
| | no folders, no endpoints, `runtime = runc` | empty tmpfs `/workspace`, fully offline, host kernel |
| Agents | environment | `OPENAI_BASE_URL`, `ANTHROPIC_BASE_URL`, model variables set; key equals the file |
| | `claude -p`, `opencode run`, `pi -p` against the stand-in (request log) | `/v1/messages` (Claude Code), `/v1/chat/completions` (opencode, Pi), each with the model and a key |
| | interactive start in tmux: Claude Code in `/workspace/A`, Pi | each reached its prompt with no first-run screens; Pi without the `fd` download |
| | interactive start of opencode (before the restructure; same image and settings) | reached its prompt after 15–20 s |
| Lifecycle | `/exit` (Claude Code); Ctrl-C then Ctrl-D (Pi) | exit code 0; nothing left |
| | closing the terminal mid-session (tmux kill) | no container, network or volume left |
| | `bash -c 'exit 7'`; piped stdin | exit 7; stdin reaches the command |
| | two sessions on one config | second reuses the same 8 relays; first keeps working after the second exits; all removed after the last |
| | endpoints edited while a session is open | next session gets a new project; the open one keeps working |
| Real server | `GET /v1/models` on `localhost:8081` through `llm` | 200 with the key, 401 without |

The old stack of the previous version (an open session and its relays) kept running untouched
through all of the above.

## 3. Not tested

- Real chat prompts against the model server in this version. The previous version's agents
  answered "sandbox ok" through it with the same agent settings.
- IPv6 endpoints (not supported: `HOST` must be a name or IPv4 address).
- Ports below 1024 on a host service (443 was tested for internet endpoints).
- Other machines: a different uid than 1000, other Docker or Compose versions (Compose must be
  2.24 or newer for `profiles: !reset`), other CPU architectures.
- `shellcheck` on the scripts (not installed here).
- IPv6: `tests/isolation.sh` has no IPv6 probe (the second review checked by hand that the agent
  has only `::1`).
- The "nobody at `.1`" branch of `tests/isolation.sh`: in every run `.1` was held by the first
  container, so that branch only runs after that container is gone. The "No route to host" answer it relies
  on was checked by hand.
- A `kill` of `sandbox.sh` alone (it doesn't end the session; see SECURITY.md).
