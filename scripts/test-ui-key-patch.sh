#!/usr/bin/env bash
# Harness for scripts/patch-ui-key.py: proves the patched UI proxy forwards a
# gateway credential, and that a `Basic` Authorization - the login proxy's, which
# is on every request once Caddy is in front - is replaced rather than trusted.
#
# Needs python3 on the host. Deploys nothing: it runs a stand-in gateway and the
# patched UI on loopback ports and tears them down.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

SRC="vendor/colibri/ui/server.py"
[[ -f "$SRC" ]] || { echo "missing $SRC - run ./install.sh once to clone the engine"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "python3 needed for this harness"; exit 1; }

WORK="$(mktemp -d)"
PIDS=()
cleanup() {
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

GW_PORT=18901
UI_PORT=18902
KEY="testkey"

cp -r "$(dirname "$SRC")" "$WORK/ui"
python3 scripts/patch-ui-key.py "$WORK/ui/server.py"

cat > "$WORK/gateway.py" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
KEY = os.environ["GW_KEY"]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        authed = (self.headers.get("Authorization") == "Bearer " + KEY
                  or self.headers.get("x-api-key") == KEY)
        if not authed:
            body = json.dumps({"error": {"message": "Invalid or missing API key."}}).encode()
            code = 401
        elif self.path.startswith("/v1/models"):
            body = json.dumps({"object": "list", "data": [{"id": "stand-in"}]}).encode()
            code = 200
        else:
            body = b"{}"
            code = 200
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
ThreadingHTTPServer(("127.0.0.1", int(os.environ["GW_PORT"])), H).serve_forever()
PY

GW_KEY="$KEY" GW_PORT="$GW_PORT" python3 "$WORK/gateway.py" &
PIDS+=($!)
sleep 1

COLI_API_KEY="$KEY" python3 "$WORK/ui/server.py" --host 127.0.0.1 --port "$UI_PORT" \
  --backend "http://127.0.0.1:$GW_PORT" >"$WORK/ui.log" 2>&1 &
PIDS+=($!)
for _ in $(seq 1 20); do
  curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$UI_PORT/" 2>/dev/null && break
  sleep 0.5
done

URL="http://127.0.0.1:$UI_PORT/v1/models"
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" "$URL"; }

fail=0
check() { # name expected actual
  if [[ "$3" == "$2" ]]; then
    echo "  OK   $1 -> $3"
  else
    echo "  FAIL $1 -> $3 (expected $2)"
    fail=1
  fi
}

echo "patched UI proxy against a gateway that requires a bearer token:"
check "Basic (login proxy credential) is replaced by the key" 200 "$(code -u 'admin:whatever')"
check "no credential at all"                                 200 "$(code)"
check "correct Bearer from the caller is honoured"            200 "$(code -H "Authorization: Bearer $KEY")"
check "wrong Bearer is NOT overridden"                        401 "$(code -H 'Authorization: Bearer wrong')"
check "x-api-key from the caller is honoured"                 200 "$(code -H "x-api-key: $KEY")"

echo
if [[ "$fail" -eq 0 ]]; then
  echo "all cases passed"
else
  echo "FAILURES - the login proxy's Basic header is not being replaced;"
  echo "the UI will show 'engine not reachable' behind Caddy."
  exit 1
fi
