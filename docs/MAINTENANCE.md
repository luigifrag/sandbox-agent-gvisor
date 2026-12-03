# Maintenance

## Update gVisor
```bash
cd gvisor
U=https://storage.googleapis.com/gvisor/releases/release/latest/x86_64
curl -fsSLO $U/gvisor.tar.bz2 && curl -fsSLO $U/gvisor.tar.bz2.sha512
sha512sum -c gvisor.tar.bz2.sha512 && tar xjf gvisor.tar.bz2 && rm gvisor.tar.bz2
./runsc --version
cd ..
sudo install -o root -g root -m 755 gvisor/runsc gvisor/containerd-shim-runsc-v1 /usr/local/lib/gvisor/
sudo install -o root -g root -m 755 gvisor/gvisor-bin/* /usr/local/lib/gvisor/gvisor-bin/
tests/isolation.sh
```
New containers use the new binary. `daemon.json` doesn't change, so Docker shouldn't need a restart
(not tested here).

## Update the agents
`docker build --no-cache -t sandbox-agent:latest agent` installs the latest releases. To pin
versions instead:
```bash
docker build -t sandbox-agent:latest \
  --build-arg CLAUDE_CODE_VERSION=2.1.334 --build-arg OPENCODE_VERSION=1.19.6 --build-arg PI_VERSION=0.73.1 agent
```
After changing `relay/`: `docker build -t sandbox-agent-relay:latest relay`.

## Clean up after a crash
Every project's containers are named `sbx-…`:
```bash
docker ps -a --filter name=sbx-          # leftovers
docker compose -p <project> down -v      # remove one project (the name is in the banner)
```

## The previous version
The version before the config file (`-w`, `-e`, `-m` options, per-folder home volumes) used the
Compose project `sandbox-agent`. Its relays (`sandbox-agent-gateway-1`, `sandbox-agent-upstream-1`),
an open session and its home volumes (`sandbox-agent-home-*`, `sandbox-agent_agent-home`) were left
running as they were. When no session of it is open:
```bash
docker compose -p sandbox-agent down                      # old relays and network
docker volume ls -q | grep -E '^sandbox-agent(-home-|_agent-home$)' | xargs -r docker volume rm
docker image rm sandbox-agent-gateway:latest              # old relay image
```

## Roll back
From the first git commit on, use git history. Earlier versions exist only as local backups on
the machine where the project was built (`.backup/` is not in git). Each holds every file except
`gvisor/`: extract it into an empty folder (`tar xzf <file> -C <folder>`) and copy `gvisor/` into it.
- Before the second review's fixes: `.backup/before-review2-fixes-2026-12-03.tar.gz`. The images
  didn't change.
- Before the config file: `.backup/before-config-redesign-2026-12-02.tar.gz` (the gVisor binaries
  were then in `bin/`, now `gvisor/`). Images: `sandbox-agent:v1-before-config`,
  `sandbox-agent-gateway:v1-before-config`.

## Uninstall
```bash
docker ps -aq --filter name=sbx- | xargs -r docker rm -f
docker image rm sandbox-agent:latest sandbox-agent-relay:latest
sudo rm /etc/docker/daemon.json          # it only contains the runsc entry; edit instead if you added more
sudo systemctl restart docker
sudo rm -rf /usr/local/lib/gvisor
```
