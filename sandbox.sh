#!/usr/bin/env bash
# sandbox.sh: run a coding agent (Claude Code, opencode, Pi) in a gVisor sandbox
# that sees only the folders and reaches only the endpoints listed in a config file.
#
#   sandbox.sh [-c CONFIG] [--] [command [args...]]
#
# A run goes through these steps (main, at the bottom, calls them in order):
#   1. parse_args          pick the config file and the command to run
#   2. read_config         read "key = value" lines; nothing in the file is executed
#   3. check_folders       resolve each folder and choose where it appears under /workspace
#   4. check_endpoints     validate each "endpoint = NAME HOST:PORT"
#   5. check_model_and_key validate model_url, model, api_key_file and runtime
#   6. check_writable_folders  refuse if the agent could change what the next run reads
#   7. build_images        build the agent and relay images if they are missing
#   8. prepare_project     name the Docker Compose project; register the cleanup
#   9. start_relays        start two relay containers per endpoint, read their addresses
#  10. write_agent_file    give the agent its endpoint names and /workspace layout
#  11. print_summary       show what the session will see
#  12. run_agent           run the command; on exit, cleanup removes what was started
#
# All container settings are in compose.yaml. This script only fills in the
# per-session values. docs/DESIGN.md explains the whole flow.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

# Settings from the config file (read_config)
CONF=""            # absolute path of the config file, symlinks resolved
CONF_PATH=""       # the same as given, made absolute without following symlinks
CONF_DIR=""        # its folder; relative paths in the config are relative to it
FOLDERS=()         # each "folder =" value, as written
ENDPOINTS=()       # each "endpoint =" value, as written
MODEL=""           # "model ="
MODEL_URL=""       # "model_url ="
API_KEY_FILE=""    # "api_key_file ="
RUNTIME=""         # "runtime ="
COMMAND=()         # command to run inside the sandbox (empty: the image's bash)

# Checked and derived values (check_*)
MOUNTS=()              # docker "-v HOST:/workspace/...[:ro]" options, one per folder
SHARE_PATH=()          # per folder: path as written, absolute, symlinks not followed
SHARE_REAL=()          #             path with symlinks resolved (what is mounted)
SHARE_RW=()            #             true when writable, false with :ro
WORKSPACE_IN_MEMORY=   # true unless exactly one folder is /workspace itself
FOLDER_LINES=()        # summary lines for print_summary
EP_NAMES=()            # per endpoint: NAME used inside the sandbox
EP_PORTS=()            #               PORT (same inside and on the target)
EP_TARGETS=()          #               HOST:PORT as this machine reaches it
API_KEY=""             # the key itself (never printed)
KEY_SOURCE="none"      # where it came from, for print_summary

# Session state (prepare_project, start_relays)
PROJECT=""         # Docker Compose project: one per config file and endpoint list
TMP=""             # temporary folder for the generated compose files
COMPOSE=()         # docker compose command with project and files
AGENT_NAME=""      # this session's agent container
HOSTS=()           # "NAME:relay address" entries for the agent's /etc/hosts

die() { echo "error: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: sandbox.sh [-c CONFIG] [--] [command [args...]]

  -c, --config FILE   settings file (default: sandbox.conf next to this script)
  -h, --help          show this help

All settings live in the config file: shared folders, the endpoints the agent may
reach, the model server, the model, the API key file and the runtime. sandbox.conf
documents the format. The command defaults to an interactive bash shell.

  sandbox.sh pi
  sandbox.sh -c ~/.config/sandbox-agent/proj.conf opencode
  sandbox.sh -c proj.conf -- bash -c 'ls -la'

Nothing is kept: the agent's home is in memory and is lost when the session ends.
EOF
}

# ~ is the home directory; other relative paths are relative to the config file.
expand_path() {
  case "$1" in
    "~")   printf '%s' "$HOME" ;;
    "~/"*) printf '%s' "$HOME/${1#"~/"}" ;;
    /*)    printf '%s' "$1" ;;
    *)     printf '%s' "$CONF_DIR/$1" ;;
  esac
}

# 1 --------------------------------------------------------------------------
parse_args() {
  CONF="$DIR/sandbox.conf"
  while [ $# -gt 0 ]; do
    case "$1" in
      -c|--config) [ $# -ge 2 ] || die "$1 needs a file"; CONF="$2"; shift 2 ;;
      -h|--help)   usage; exit 0 ;;
      --)          shift; break ;;
      -*)          echo "error: unknown option $1 (all settings are in the config file)" >&2
                   usage >&2; exit 2 ;;
      *)           break ;;
    esac
  done
  COMMAND=("$@")
}

# 2 --------------------------------------------------------------------------
# Format: "key = value" per line; lines starting with # are comments. Unknown
# keys, malformed lines and single-value keys given twice are errors.
read_config() {
  local given="$CONF" line key val n=0
  CONF_PATH="$(realpath -s -m -- "$given")"
  CONF="$(realpath -e -- "$given" 2>/dev/null)" || die "config file not found: $given"
  [ -f "$CONF" ] || die "config is not a file: $CONF"
  CONF_DIR="$(dirname -- "$CONF")"

  local re_skip='^[[:space:]]*(#.*)?$'
  local re_kv='^[[:space:]]*([a-z_]+)[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$'
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    if [[ "$line" =~ $re_skip ]]; then continue; fi
    [[ "$line" =~ $re_kv ]] || die "$CONF:$n: expected 'key = value', got: $line"
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    case "$key" in
      folder)       FOLDERS+=("$val") ;;
      endpoint)     ENDPOINTS+=("$val") ;;
      model)        set_once MODEL "$key" "$val" "$n" ;;
      model_url)    set_once MODEL_URL "$key" "$val" "$n" ;;
      api_key_file) set_once API_KEY_FILE "$key" "$val" "$n" ;;
      runtime)      set_once RUNTIME "$key" "$val" "$n" ;;
      *) die "$CONF:$n: unknown setting '$key' (known: folder, endpoint, model_url, model, api_key_file, runtime)" ;;
    esac
  done < "$CONF"
}

set_once() {  # VARIABLE key value line-number
  [ -z "${!1}" ] || die "$CONF:$4: $2 is set twice"
  printf -v "$1" '%s' "$3"
}

# 3 --------------------------------------------------------------------------
# One folder is /workspace itself. Zero or several: /workspace is an in-memory
# folder, and the folders sit side by side in it as /workspace/<folder name>.
# No folder is mounted inside another host folder (Docker would create the
# mount point as an empty folder in your real folder).
check_folders() {
  local f p r ro prev target name k
  local targets=()
  for f in "${FOLDERS[@]}"; do
    ro=false
    case "$f" in *:ro) ro=true; f="${f%:ro}" ;; esac
    # docker's -v syntax splits on ':', so such paths can't be passed safely.
    [[ "$f" != *:* ]] || die "folder paths cannot contain ':' ($f)"
    p="$(expand_path "$f")"
    r="$(realpath -e -- "$p" 2>/dev/null)" || die "folder does not exist: $f"
    [ -d "$r" ] || die "not a directory: $r"
    [[ "$r" != *:* ]] || die "folder $f leads to a path containing ':' ($r)"
    case "$r" in /|"$HOME") die "refusing to share $r; pick a project folder" ;; esac
    for prev in "${SHARE_REAL[@]}"; do
      [ "$prev" != "$r" ] || die "folder listed twice: $r"
    done
    SHARE_PATH+=("$(realpath -s -m -- "$p")"); SHARE_REAL+=("$r")
    if [ "$ro" = true ]; then SHARE_RW+=(false); else SHARE_RW+=(true); fi

    if [ ${#FOLDERS[@]} -eq 1 ]; then
      target=/workspace
    else
      name="$(basename -- "$r")"; name="${name//[^A-Za-z0-9._-]/_}"
      target="/workspace/$name"; k=2
      while printf '%s\n' "${targets[@]}" | grep -qxF -- "$target"; do
        target="/workspace/$name-$k"; k=$((k + 1))
      done
    fi
    targets+=("$target")

    if [ "$ro" = true ]; then
      MOUNTS+=(-v "$r:$target:ro"); FOLDER_LINES+=("$r -> $target (read-only)")
    else
      MOUNTS+=(-v "$r:$target");    FOLDER_LINES+=("$r -> $target")
    fi
  done

  if [ ${#FOLDERS[@]} -eq 1 ]; then WORKSPACE_IN_MEMORY=false; else WORKSPACE_IN_MEMORY=true; fi
  [ ${#FOLDERS[@]} -gt 0 ] || FOLDER_LINES+=("none: /workspace is an empty in-memory folder")
}

# 4 --------------------------------------------------------------------------
# "endpoint = NAME HOST:PORT": the agent reaches HOST:PORT as NAME:PORT. HOST and
# PORT end up in a socat address, so they are checked strictly.
check_endpoints() {
  local e name host port prev
  local re_ep='^([^[:space:]]+)[[:space:]]+([A-Za-z0-9.-]+):([0-9]{1,5})$'
  local re_name='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$'
  for e in "${ENDPOINTS[@]}"; do
    [[ "$e" =~ $re_ep ]] || die "endpoint must be 'NAME HOST:PORT', got: $e"
    name="${BASH_REMATCH[1]}"; host="${BASH_REMATCH[2]}"; port=$((10#${BASH_REMATCH[3]}))
    [[ "$name" =~ $re_name && "$name" =~ [a-z] ]] \
      || die "endpoint name '$name' must be a lowercase hostname (letters, digits, '-', '.')"
    [ "$name" != localhost ] || die "'localhost' cannot be an endpoint name: inside the sandbox it is the agent itself"
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "port out of range: $e"
    for prev in "${EP_NAMES[@]}"; do
      [ "$prev" != "$name" ] || die "endpoint name used twice: $name"
    done
    EP_NAMES+=("$name"); EP_PORTS+=("$port"); EP_TARGETS+=("$host:$port")
  done
}

# 5 --------------------------------------------------------------------------
check_model_and_key() {
  local re_url='^(https?)://([a-z0-9.-]+)(:([0-9]{1,5}))?(/[A-Za-z0-9._~/-]*)?$'
  local scheme host port i found=""

  # model_url must point at one of the endpoints, on that endpoint's port.
  if [ -n "$MODEL_URL" ]; then
    [[ "$MODEL_URL" =~ $re_url ]] || die "model_url must look like http://NAME:PORT, got: $MODEL_URL"
    scheme="${BASH_REMATCH[1]}"; host="${BASH_REMATCH[2]}"; port="${BASH_REMATCH[4]}"
    if [ -z "$port" ]; then
      if [ "$scheme" = https ]; then port=443; else port=80; fi
    fi
    for i in "${!EP_NAMES[@]}"; do
      [ "${EP_NAMES[$i]}" != "$host" ] || found="$i"
    done
    [ -n "$found" ] || die "model_url host '$host' is not an endpoint name in $CONF"
    [ "$((10#$port))" -eq "${EP_PORTS[$found]}" ] \
      || die "model_url port $port is not the port of endpoint '$host' (${EP_PORTS[$found]})"
    MODEL_URL="${MODEL_URL%/}"
  fi

  [[ ! "$MODEL" =~ [[:cntrl:]] ]] || die "model contains control characters"

  # The key is read here and handed to the agent as an environment variable.
  if [ -n "$API_KEY_FILE" ]; then
    KEY_SOURCE="$(expand_path "$API_KEY_FILE")"
    [ -f "$KEY_SOURCE" ] && [ -r "$KEY_SOURCE" ] || die "cannot read api_key_file $KEY_SOURCE"
    IFS= read -r API_KEY < "$KEY_SOURCE" || true
    API_KEY="${API_KEY%$'\r'}"
    [ -n "$API_KEY" ] || die "API key file is empty: $KEY_SOURCE"
    [[ ! "$API_KEY" =~ [[:space:][:cntrl:]] ]] \
      || die "API key contains whitespace or control characters: $KEY_SOURCE"
  fi

  RUNTIME="${RUNTIME:-runsc}"
  case "$RUNTIME" in runsc|runc) ;; *) die "runtime must be runsc or runc, got: $RUNTIME" ;; esac
}

# 6 --------------------------------------------------------------------------
# The agent can change anything in a writable folder, including replacing a
# subfolder with a symlink. So nothing the next run reads may be inside one:
# not another folder (it could swap it for any host folder, or write to it even
# when it is :ro), not the config (it could add folders and endpoints, or set
# runtime = runc), not the key file, and not this launcher's own folder.
# Paths are compared both as written and with symlinks resolved, so a path that
# passes through a symlink inside a writable folder is refused too.
check_writable_folders() {
  local i real name
  for i in "${!SHARE_REAL[@]}"; do
    name="${SHARE_PATH[$i]}"
    [ "$name" = "${SHARE_REAL[$i]}" ] || name="$name (-> ${SHARE_REAL[$i]})"
    not_in_writable_folder "folder $name" "${SHARE_PATH[$i]}" "${SHARE_REAL[$i]}" "$i" \
      "share only the outer folder, or make the outer one :ro"
  done
  not_in_writable_folder "the config file $CONF" "$CONF_PATH" "$CONF" "" \
    "keep configs outside the folders they share, e.g. in ~/.config/sandbox-agent/"
  if [ -n "$API_KEY_FILE" ]; then
    real="$(realpath -e -- "$KEY_SOURCE")"
    not_in_writable_folder "api_key_file $KEY_SOURCE" "$(realpath -s -m -- "$KEY_SOURCE")" "$real" "" \
      "keep the key file outside the shared folders"
  fi
  real="$(cd "$DIR" && pwd -P)"
  not_in_writable_folder "this launcher ($DIR)" "$DIR" "$real" "" \
    "don't share a folder that contains sandbox-agent"
}

# Dies when the path (as written or resolved) is in or below a writable folder,
# other than the folder with index SKIP (a folder is not checked against itself).
not_in_writable_folder() {  # description path-as-written path-resolved SKIP hint
  local i p f
  for i in "${!SHARE_REAL[@]}"; do
    [ "$i" != "$4" ] && [ "${SHARE_RW[$i]}" = true ] || continue
    for p in "$2" "$3"; do
      for f in "${SHARE_PATH[$i]}" "${SHARE_REAL[$i]}"; do
        case "$p/" in "$f/"*)
          die "$1 is inside the writable folder ${SHARE_REAL[$i]}," \
              "so the agent could change it for the next run; $5" ;;
        esac
      done
    done
  done
}

# 7 --------------------------------------------------------------------------
build_images() {
  build_if_missing sandbox-agent:latest "$DIR/agent"
  [ ${#EP_NAMES[@]} -eq 0 ] || build_if_missing sandbox-agent-relay:latest "$DIR/relay"
}

build_if_missing() {  # IMAGE CONTEXT
  docker image inspect "$1" >/dev/null 2>&1 && return 0
  echo "building image $1 from $2 ..." >&2
  docker build -t "$1" "$2" >&2
}

# 8 --------------------------------------------------------------------------
# One Compose project per config file and endpoint list: different configs never
# share relays or a network, and editing the endpoints while a session is open
# gives the next session a new project instead of changing the open one.
prepare_project() {
  local base
  base="$(basename -- "$CONF")"; base="${base%.conf}"
  base="$(printf '%s' "$base" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9-' '-' | cut -c1-24)"
  PROJECT="sbx-$base-$(printf '%s\n' "$CONF" "${EP_TARGETS[@]}" "${EP_NAMES[@]}" | sha256sum | cut -c1-8)"
  AGENT_NAME="$PROJECT-agent-$$"
  COMPOSE=(docker compose -p "$PROJECT" -f "$DIR/compose.yaml")
  TMP="$(mktemp -d)"
  trap cleanup EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
}

# On exit (also Ctrl-C, kill, closed terminal): remove this session's agent
# container if it is still there, then the relays, network and socket volume,
# unless another session of the same project is still running.
cleanup() {
  docker rm -f "$AGENT_NAME" >/dev/null 2>&1 || true
  if [ -z "$(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" \
                          --filter "label=com.docker.compose.service=agent")" ]; then
    "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 \
      || echo "warning: could not remove the relays; run: docker compose -p $PROJECT down -v" >&2
  fi
  rm -rf "$TMP"
}

# 9 --------------------------------------------------------------------------
# For endpoint number N, two copies of the compose.yaml templates:
#   epN-NAME-out  relay.sh out epN HOST:PORT   (host network)
#   epN-NAME-in   relay.sh in  epN PORT        (sandbox network)
# Then the address of each in-relay, for the agent's /etc/hosts.
start_relays() {
  [ ${#EP_NAMES[@]} -gt 0 ] || return 0
  case "$DIR" in *"'"*|*$'\n'*) die "the path of this folder contains a quote or newline: $DIR" ;; esac

  local file="$TMP/relays.yaml" i id svc half cid ip out services=()
  {
    echo "# Generated by sandbox.sh for one session; deleted when it ends."
    echo "# Settings come from the templates in compose.yaml."
    echo "services:"
    for i in "${!EP_NAMES[@]}"; do
      id="ep$((i + 1))"; svc="$id-${EP_NAMES[$i]//./-}"
      services+=("$svc-in" "$svc-out")
      cat <<EOF
  $svc-out:
    extends: {file: '$DIR/compose.yaml', service: relay-out}
    profiles: !reset []
    command: ["relay.sh", "out", "$id", "${EP_TARGETS[$i]}"]
  $svc-in:
    extends: {file: '$DIR/compose.yaml', service: relay-in}
    profiles: !reset []
    command: ["relay.sh", "in", "$id", "${EP_PORTS[$i]}"]
EOF
    done
  } > "$file"
  COMPOSE+=(-f "$file")

  if ! out="$("${COMPOSE[@]}" up -d "${services[@]}" 2>&1)"; then
    echo "$out" >&2; die "could not start the relays"
  fi

  for i in "${!EP_NAMES[@]}"; do
    svc="ep$((i + 1))-${EP_NAMES[$i]//./-}"
    for half in out in; do
      [ -n "$("${COMPOSE[@]}" ps -q "$svc-$half")" ] \
        || die "relay $svc-$half is not running; see: docker compose -p $PROJECT logs"
    done
    cid="$("${COMPOSE[@]}" ps -q "$svc-in")"
    ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$cid")"
    [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "could not read the address of relay $svc-in"
    HOSTS+=("${EP_NAMES[$i]}:$ip")
  done
}

# 10 -------------------------------------------------------------------------
# gVisor can't use Docker's embedded DNS, so endpoint names reach the agent as
# /etc/hosts entries (extra_hosts). Nothing else resolves.
write_agent_file() {
  local file="$TMP/agent.yaml" h
  {
    echo "# Generated by sandbox.sh for one session; deleted when it ends."
    echo "services:"
    echo "  agent:"
    if [ ${#HOSTS[@]} -gt 0 ]; then
      echo "    extra_hosts:"
      for h in "${HOSTS[@]}"; do echo "      - \"$h\""; done
    else
      echo "    extra_hosts: []"
    fi
    if [ "$WORKSPACE_IN_MEMORY" = true ]; then
      echo "    volumes:"
      echo "      - type: tmpfs"
      echo "        target: /workspace"
      echo "        tmpfs:"
      echo "          mode: 01777"
    fi
  } > "$file"
  COMPOSE+=(-f "$file")
}

# 11 -------------------------------------------------------------------------
print_summary() {
  local l i
  {
    echo "sandbox: config $CONF (project $PROJECT, runtime $RUNTIME)"
    for l in "${FOLDER_LINES[@]}"; do echo "  folder    $l"; done
    for i in "${!EP_NAMES[@]}"; do echo "  endpoint  ${EP_NAMES[$i]}:${EP_PORTS[$i]} -> ${EP_TARGETS[$i]}"; done
    [ ${#EP_NAMES[@]} -gt 0 ] || echo "  endpoint  none: the agent is fully offline"
    echo "  model     ${MODEL:-<none>} at ${MODEL_URL:-<no model_url: agents use their own defaults>}"
    echo "  api key   $KEY_SOURCE"
    echo "  home      in memory: everything in it is lost when the session ends"
    if [ -n "$MODEL_URL" ] && [ -z "$MODEL" ]; then
      echo "note: model_url without model: opencode and Pi start with no model configured"
    fi
  } >&2
}

# 12 -------------------------------------------------------------------------
run_agent() {
  local i endpoints="" status
  for i in "${!EP_NAMES[@]}"; do endpoints+="${endpoints:+ }${EP_NAMES[$i]}:${EP_PORTS[$i]}"; done
  # Read by compose.yaml (agent.environment) and passed to the agent's entrypoint.
  export AGENT_RUNTIME="$RUNTIME" LLM_MODEL="$MODEL" MODEL_URL="$MODEL_URL" \
         LLM_API_KEY="$API_KEY" SANDBOX_ENDPOINTS="$endpoints"

  local opts=(--rm --no-deps --name "$AGENT_NAME")
  [ -t 0 ] || opts+=(-T)   # no TTY when stdin is a pipe or a script
  set +e
  "${COMPOSE[@]}" run "${opts[@]}" "${MOUNTS[@]}" agent "${COMMAND[@]}"
  status=$?
  set -e
  exit "$status"           # the EXIT trap runs cleanup
}

main() {
  parse_args "$@"
  read_config
  check_folders
  check_endpoints
  check_model_and_key
  check_writable_folders
  build_images
  prepare_project
  start_relays
  write_agent_file
  print_summary
  run_agent
}

main "$@"
