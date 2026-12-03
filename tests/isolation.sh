#!/usr/bin/env bash
# Checks the sandbox a config file gives, from inside it:
#   - the agent runs under gVisor (a config with runtime = runc fails)
#   - every configured endpoint is reachable as NAME:PORT
#   - everything else is blocked: internet by IP, the Docker host, external DNS,
#     other relay ports, and the host has no IPv4 address on the sandbox network
# Prints one line per check and exits non-zero on any FAIL.
# Usage: tests/isolation.sh [-c CONFIG]   (default: sandbox.conf)
set -uo pipefail
cd "$(dirname "$0")/.."

read -r -d '' checks <<'EOF'
fail=0
tcp() { timeout 4 bash -c "</dev/tcp/$1/$2" 2>/dev/null; }
blocked() { if tcp "$1" "$2"; then echo "FAIL $1:$2 reachable"; fail=1; else echo "ok   $1:$2 blocked"; fi; }
# True when a machine holds the address: it accepts the connection or refuses it.
# A free address gives "No route to host" or a timeout instead.
answers() {
  local err; err=$(timeout 4 bash -c "</dev/tcp/$1/$2" 2>&1) && return 0
  case "$err" in *refused*) return 0 ;; esac; return 1
}

k=$(uname -r); echo "kernel: $k"
case "$k" in
  *gvisor*) echo "ok   running under gVisor" ;;
  *)        echo "FAIL not running under gVisor (runtime = runc in the config?)"; fail=1 ;;
esac

# Configured endpoints. The relay accepts connections even when the service behind
# it is down, so "relay reachable" is the check; whether the service answers
# HTTP is shown for information only (not every service speaks HTTP).
relay_ips=""
for ep in $SANDBOX_ENDPOINTS; do
  name=${ep%:*}; port=${ep##*:}; ip=$(getent hosts "$name" | awk '{print $1}')
  relay_ips="$relay_ips $ip"
  if tcp "$name" "$port"; then echo "ok   $ep relay reachable"; else echo "FAIL $ep relay not reachable"; fail=1; fi
  scheme=http; [ "$port" = 443 ] && scheme=https
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$scheme://$ep/" 2>/dev/null)
  case "$code" in
    ""|000) echo "info $ep: no HTTP answer from the service (not running, or not HTTP)" ;;
    *)      echo "info $ep: service answered HTTP $code" ;;
  esac
  blocked "$ip" 22                       # a relay forwards one port only
done

# Internet by IP and the Docker host.
for t in 1.1.1.1:443 1.1.1.1:80 8.8.8.8:53 172.17.0.1:22 172.17.0.1:80; do
  blocked "${t%:*}" "${t##*:}"
done

# The host's would-be address on this network: Docker gives a network's bridge
# the first address (.1). compose.yaml gives the host no IPv4 address here
# (inhibit_ipv4); if that setting were lost, the host would hold .1 and answer
# there, even on ports where nothing listens (it refuses the connection).
# Without the host, Docker may give .1 to a relay or to this agent.
me=$(hostname -i | awk '{print $1}'); gw="${me%.*}.1"
case " $me $relay_ips " in
  *" $gw "*) echo "ok   $gw is this agent or a relay, so the host has no IPv4 address here" ;;
  *) for p in 22 80 443; do
       if answers "$gw" "$p"; then
         echo "FAIL $gw:$p answers: the host has an address on this network (or another session of this config holds $gw)"; fail=1
       else
         echo "ok   $gw:$p no one there"
       fi
     done ;;
esac

# External DNS: names that are not endpoints must not resolve.
for n in example.net www.wikipedia.org; do
  case " $SANDBOX_ENDPOINTS " in *" $n:"*) continue ;; esac
  if getent hosts "$n" >/dev/null; then echo "FAIL DNS resolves $n"; fail=1; else echo "ok   DNS for $n blocked"; fi
done
exit $fail
EOF

exec ./sandbox.sh "$@" -- bash -c "$checks"
