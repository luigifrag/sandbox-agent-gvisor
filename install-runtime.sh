#!/usr/bin/env bash
# Registers gVisor with Docker. Run with: sudo ./install-runtime.sh
#  - copies ./gvisor/runsc and ./gvisor/gvisor-bin to /usr/local/lib/gvisor (root-owned,
#    so dockerd never executes a binary your user account can modify)
#  - writes /etc/docker/daemon.json (refuses to overwrite an existing one)
#  - restarts Docker, which briefly stops running containers
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
DEST=/usr/local/lib/gvisor
CONF=/etc/docker/daemon.json

[ "$(id -u)" -eq 0 ] || { echo "run as root (sudo)" >&2; exit 1; }
[ -x "$DIR/gvisor/runsc" ] || { echo "missing $DIR/gvisor/runsc" >&2; exit 1; }
if [ -e "$CONF" ]; then
  echo "$CONF already exists; add this under \"runtimes\" by hand:" >&2
  echo "  \"runsc\": { \"path\": \"$DEST/runsc\" }" >&2
  exit 1
fi

install -d -o root -g root -m 755 "$DEST" "$DEST/gvisor-bin"
install -o root -g root -m 755 "$DIR/gvisor/runsc" "$DIR/gvisor/containerd-shim-runsc-v1" "$DEST/"
install -o root -g root -m 755 "$DIR"/gvisor/gvisor-bin/* "$DEST/gvisor-bin/"

cat > "$CONF" <<EOF
{
  "runtimes": {
    "runsc": { "path": "$DEST/runsc" }
  }
}
EOF
echo "installed $DEST, wrote $CONF"
systemctl restart docker
docker info --format '{{json .Runtimes}}' | grep -q '"runsc"' && echo "runsc registered"
