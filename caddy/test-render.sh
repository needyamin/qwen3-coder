#!/usr/bin/env bash
# Local harness: exercise resolve_ui_auth + render_caddyfile without deploying.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
source ./install.sh

echo "=== case 1: generated login (auto), no .env yet ==="
COLI_MODE=web
UI_AUTH_MODE=auto
UI_PASSWORD=""
rm -f .env
resolve_ui_auth
render_caddyfile
FIRST="$UI_PASSWORD"
echo "password: [$FIRST] len=${#FIRST}"

echo
echo "=== case 2: re-run reuses the password from .env ==="
printf "UI_PASSWORD='%s'\n" "$FIRST" > .env
UI_PASSWORD=""
resolve_ui_auth
[[ "$UI_PASSWORD" == "$FIRST" ]] && echo "REUSED OK" || { echo "MISMATCH: [$UI_PASSWORD]"; exit 1; }

echo
echo "=== case 3: --ui-password with hostile characters ==="
UI_AUTH_MODE=set
UI_PASSWORD='p@ss w0rd#$%^&*()_+{}|:"<>?'
resolve_ui_auth
render_caddyfile
grep -cE '^[[:space:]]*basic_auth[[:space:]]*\{' caddy/Caddyfile

echo
echo "=== case 4: --no-ui-auth leaves no basic_auth at all ==="
UI_AUTH_MODE=off
UI_PASSWORD=""
resolve_ui_auth
render_caddyfile
if grep -qE '^[[:space:]]*basic_auth[[:space:]]*\{' caddy/Caddyfile; then echo "FAIL: basic_auth still present"; exit 1; else echo "OK: no basic_auth block"; fi
grep -n "UI login is OFF" caddy/Caddyfile

echo
echo "=== case 5: single quote is refused ==="
UI_AUTH_MODE=set
UI_PASSWORD="it's"
( resolve_ui_auth ) && echo "FAIL: should have died" || echo "OK: refused"

echo
echo "=== case 6: serve-only writes no login and renders nothing ==="
COLI_MODE=serve
UI_AUTH_MODE=auto
UI_PASSWORD=""
resolve_ui_auth
echo "UI_PASSWORD=[${UI_PASSWORD}] mode=${UI_AUTH_MODE}"

rm -f .env caddy/Caddyfile

rm -f .env caddy/Caddyfile
