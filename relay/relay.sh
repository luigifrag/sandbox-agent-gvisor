#!/bin/sh
# relay.sh: the only program between the agent and anything outside the sandbox.
# Each allowed endpoint gets two relays (copies of the relay-in and relay-out
# templates in compose.yaml), joined by a unix socket in the project's /sock volume:
#   in   (sandbox network): TCP :PORT     -> /sock/ID.sock
#   out  (host network):    /sock/ID.sock -> HOST:PORT, resolved and reached from the host
# The out relay has no TCP listener, so it can only be used through the socket.
# Usage: relay.sh in ID PORT | relay.sh out ID HOST:PORT
set -eu

die() { echo "relay: $*" >&2; exit 2; }
# Whole-value regex match; values with a newline never match.
matches() {
  case "$1" in *'
'*) return 1 ;; esac
  printf '%s' "$1" | grep -Eq "^($2)\$"
}

role="${1:-}"; id="${2:-}"; arg="${3:-}"
matches "$id" 'ep[0-9]{1,3}' || die "bad id '$id'"
# The values are spliced into socat addresses, so they are checked strictly.
case "$role" in
  in)
    matches "$arg" '[0-9]{1,5}' && [ "$arg" -ge 1 ] && [ "$arg" -le 65535 ] || die "bad port '$arg'"
    exec socat "TCP-LISTEN:$arg,fork,reuseaddr" "UNIX-CONNECT:/sock/$id.sock"
    ;;
  out)
    matches "$arg" '[A-Za-z0-9.-]+:[0-9]{1,5}' || die "bad target '$arg' (want host:port)"
    echo "relay $id: /sock/$id.sock -> $arg" >&2
    exec socat "UNIX-LISTEN:/sock/$id.sock,fork,unlink-early,mode=600" "TCP:$arg"
    ;;
  *)
    die "usage: relay.sh in ID PORT | relay.sh out ID HOST:PORT"
    ;;
esac
