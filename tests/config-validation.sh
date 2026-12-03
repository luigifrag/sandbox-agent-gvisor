#!/usr/bin/env bash
# Checks that sandbox.sh rejects bad config files and options with a clear error.
# Every case expects an "error:" line containing a given text. All these errors
# happen before anything is started. The last case checks that an allowed layout
# is not refused: it runs a short offline session, so Docker must be running.
# Usage: tests/config-validation.sh
set -uo pipefail
cd "$(dirname "$0")/.."

t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
mkdir "$t/A"; : > "$t/empty.key"; printf 'a b\n' > "$t/space.key"
# For the writable-folder cases: a subfolder, a key file and a copy of the
# launcher inside A, a symlink inside A that leads out of it, a symlink outside A
# that leads into it, and a symlink to a folder whose name contains ':'.
mkdir -p "$t/A/sub" "$t/A/copy" "$t/out/data" "$t/c:d"
echo abc > "$t/A/k.key"; cp sandbox.sh compose.yaml "$t/A/copy/"
ln -s "$t/out" "$t/A/link"; ln -s "$t/A/sub" "$t/lnk"; ln -s "$t/c:d" "$t/colon"
printf 'folder = .\n' > "$t/A/inner.conf"
launcher=./sandbox.sh
pass=0; fail=0

check() {  # description, expected text, sandbox.sh arguments...
  local what="$1" want="$2" got; shift 2
  got="$("$launcher" "$@" -- true 2>&1 </dev/null | grep -m1 '^error' || true)"
  if [[ "$got" == *"$want"* ]]; then
    pass=$((pass + 1)); printf 'ok   %s\n' "$what"
  else
    fail=$((fail + 1)); printf 'FAIL %s\n     expected: %s\n     got:      %s\n' "$what" "$want" "${got:-<no error>}"
  fi
}
config() {  # description, expected text, config lines...
  local what="$1" want="$2"; shift 2
  printf '%s\n' "$@" > "$t/test.conf"
  check "$what" "$want" -c "$t/test.conf"
}

check  "old option -w"           "unknown option -w"                  -w /tmp
check  "missing config file"     "config file not found"              -c "$t/nope.conf"
config "unknown key"             "unknown setting 'foo'"              "foo = bar"
config "line without ="          "expected 'key = value'"             "folder A"
config "single key twice"        "model is set twice"                 "model = a" "model = b"
config "missing folder"          "folder does not exist"              "folder = nope"
config "':' in a folder path"    "cannot contain ':'"                 "folder = A:x"
config "home folder"             "refusing to share"                  "folder = ~"
config "same folder twice"       "folder listed twice"                "folder = A" "folder = A/"
config "endpoint without port"   "must be 'NAME HOST:PORT'"           "endpoint = svc localhost"
config "endpoint name casing"    "must be a lowercase hostname"       "endpoint = Svc_1 localhost:9101"
config "endpoint name is an IP"  "must be a lowercase hostname"       "endpoint = 10.0.0.1 localhost:9101"
config "endpoint name localhost" "cannot be an endpoint name"         "endpoint = localhost localhost:9101"
config "port out of range"       "port out of range"                  "endpoint = svc localhost:99999"
config "endpoint name twice"     "endpoint name used twice"           "endpoint = svc localhost:1" "endpoint = svc localhost:2"
config "socat option injection"  "must be 'NAME HOST:PORT'"           "endpoint = svc localhost:9101,fork"
config "model_url not endpoint"  "is not an endpoint name"            "endpoint = svc localhost:1" "model_url = http://other:1"
config "model_url wrong port"    "is not the port of endpoint"        "endpoint = svc localhost:1" "model_url = http://svc:2"
config "model_url malformed"     "model_url must look like"           "endpoint = svc localhost:1" "model_url = svc:1"
config "unknown runtime"         "runtime must be runsc or runc"      "runtime = kata"
config "missing key file"        "cannot read api_key_file"           "api_key_file = nokey"
config "key with a space"        "whitespace or control characters"   "api_key_file = space.key"
config "empty key file"          "API key file is empty"              "api_key_file = empty.key"
config "':' behind a symlink"    "leads to a path containing ':'"     "folder = colon"

# Nothing the next run reads may be inside a writable folder.
check  "config in its own folder" "the config file"                   -c "$t/A/inner.conf"
config "key file in a folder"    "api_key_file"                       "folder = A" "api_key_file = A/k.key"
config ":ro folder in a writable one" "is inside the writable folder" "folder = A" "folder = A/sub:ro"
config "writable inside writable" "is inside the writable folder"     "folder = A" "folder = A/sub"
config "path through a symlink in a folder" "is inside the writable folder" "folder = A" "folder = A/link/data"
config "symlink into a folder"   "is inside the writable folder"      "folder = A" "folder = lnk"
launcher="$t/A/copy/sandbox.sh"
config "launcher in a folder"    "this launcher"                      "folder = A"
launcher=./sandbox.sh

# Allowed: a writable folder inside a read-only one (the agent can't change the
# read-only one). This starts a short offline session.
printf '%s\n' "folder = A:ro" "folder = A/sub" > "$t/test.conf"
if got="$(./sandbox.sh -c "$t/test.conf" -- true 2>&1 </dev/null)"; then
  pass=$((pass + 1)); echo "ok   writable folder inside a :ro one is allowed"
else
  fail=$((fail + 1)); printf 'FAIL writable folder inside a :ro one is allowed\n     got: %s\n' \
    "$(printf '%s\n' "$got" | grep -m1 '^error' || printf '%s' "$got" | tail -1)"
fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
