#!/usr/bin/env bash
# entrypoint.sh - assemble the colibri command line from environment variables.
#
# Why this exists: `--api-key ""` is NOT the same as omitting --api-key. An empty
# value would demand an empty bearer token and reject every real request. Same
# trap for --cors-origin. So flags are added only when their variable is set.
#
# Pass explicit arguments to bypass this entirely:
#   docker run ... colibri-qwen3 info
#   docker run ... colibri-qwen3 chat --model /model/snapshot
set -Eeuo pipefail

COLI=(python3 /app/c/coli)

# Explicit subcommand -> run it verbatim, no defaults injected.
if [[ $# -gt 0 ]]; then
  exec "${COLI[@]}" "$@"
fi

MODE="${COLI_MODE:-web}"          # web = API + chat UI, serve = API only
MODEL="${COLI_MODEL:-/model}"
MODEL_ID="${MODEL_ID:-qwen3-coder-30b-a3b}"
RAM="${COLI_RAM:-0}"              # 0 = engine auto (~88% of free RAM)
KV_SLOTS="${KV_SLOTS:-1}"
MAX_QUEUE="${MAX_QUEUE:-1}"        # 1: a second request queues, it does not
QUEUE_TIMEOUT="${QUEUE_TIMEOUT:-120}"  # fight the first for 4 cores
THREADS="${THREADS:-}"

# Listen ports are FIXED inside the container. The host-side ports are a
# compose concern: compose maps "${API_PORT}:8000". If these followed API_PORT
# instead, changing the host port would silently break the port mapping -
# the server would listen on 9000 while Docker forwarded to 8000.
LISTEN_API=8000
# `coli web` puts the chat UI on the API port + 790, so 8000 -> 8790.
LISTEN_UI=8790

# The engine sizes its OpenMP pool from the host CPU. Docker hides the host
# topology, so if install.sh measured it we pass it through explicitly.
if [[ -n "$THREADS" ]]; then
  export OMP_NUM_THREADS="$THREADS"
fi

if [[ ! -d "$MODEL" ]]; then
  echo "[fatal] model directory not found: $MODEL" >&2
  echo "        mount it with -v /path/on/host:/model, or set COLI_MODEL." >&2
  exit 1
fi

args=(
  "$MODE"
  --host 0.0.0.0
  --port "$LISTEN_API"
  --model "$MODEL"
  --model-id "$MODEL_ID"
  --ram "$RAM"
  --kv-slots "$KV_SLOTS"
  --max-queue "$MAX_QUEUE"
  --queue-timeout "$QUEUE_TIMEOUT"
)

# Host-header guard (DNS-rebinding protection).
#
# '*' disables the guard. It is the default because the user asked for an
# unrestricted interface, but understand what it costs: with the guard off, an
# attacker can rebind evil.com -> this box, the browser then treats the call as
# SAME-ORIGIN, and no CORS check happens at all - so a specific --cors-origin
# would be silently bypassed.
#
# Setting ALLOWED_HOST to a comma-separated list re-enables the guard and costs
# nothing functionally. Example: ALLOWED_HOST=192.168.1.50,colibri.lan
if [[ "${ALLOWED_HOST:-*}" == "*" ]]; then
  args+=(--allowed-host '*')
else
  IFS=',' read -ra _hosts <<< "$ALLOWED_HOST"
  for _h in "${_hosts[@]}"; do
    _h="${_h//[[:space:]]/}"
    [[ -n "$_h" ]] && args+=(--allowed-host "$_h")
  done
  # The image healthcheck and install.sh's readiness probe both connect to
  # 127.0.0.1, which sends `Host: 127.0.0.1`. Omitting these makes the guard
  # 403 its own healthcheck, so the container stays "unhealthy" forever and
  # install.sh aborts - which is exactly what happened before this was fixed.
  args+=(--allowed-host 127.0.0.1 --allowed-host localhost)
fi

# CORS. Repeatable; '*' makes the API callable from any origin (any page, any
# port, any other machine). Required for cross-origin browser clients.
if [[ -n "${CORS_ORIGIN:-}" ]]; then
  args+=(--cors-origin "$CORS_ORIGIN")
fi

# Auth is opt-in. Unset => the API is open to anyone who can reach the port.
if [[ -n "${API_KEY:-}" ]]; then
  args+=(--api-key "$API_KEY")
fi

if [[ "$MODE" == "web" ]]; then
  echo "[colibri] API  : 0.0.0.0:${LISTEN_API}"
  echo "[colibri] UI   : 0.0.0.0:${LISTEN_UI}"
else
  echo "[colibri] API  : 0.0.0.0:${LISTEN_API} (no UI in serve mode)"
fi
echo "[colibri] model: ${MODEL}"
if [[ -n "${API_KEY:-}" ]]; then
  echo "[colibri] auth : enabled (bearer token, value not logged)"
else
  echo "[colibri] auth : DISABLED - anyone who can reach this port gets the CPU"
fi
echo "[colibri] cors : ${CORS_ORIGIN:-<unset>}"
echo "[colibri] host-guard: ${ALLOWED_HOST:-* (disabled)}"

# COLI_MODE and COLI_RAM are this script's own variables - their values are
# already in the flag list above. Leaving them exported makes the engine print
# '[env] unknown variable COLI_MODE -- did you mean COLI_MODEL?', which reads
# like a misconfiguration when it is only noise.
unset COLI_MODE COLI_RAM

# Never log "${args[@]}": it would put the bearer token in `docker logs`,
# which is persisted, and in `docker exec ps`. That is a real credential leak.
exec "${COLI[@]}" "${args[@]}"
