#!/usr/bin/env bash
#
# install.sh - one-shot deploy of Qwen3-Coder-30B-A3B (Q3) on CPU, in Docker,
#              with a LAN-reachable, CORS-open OpenAI-compatible API + chat UI.
#
#   ./install.sh                 # full install, then start
#   ./install.sh --check         # machine report only, changes nothing
#   ./install.sh --serve-only    # API only, no chat UI
#   ./install.sh --api-key s3cr3t
#   ./install.sh --down          # stop and remove the container
#
# Idempotent: re-running skips the clone, the image build and the model
# download when they are already done. Use --rebuild / --update to force.
#
# Target hardware: x86-64 with AVX2 (Skylake / 6th-gen i7 and newer), 16 GB RAM,
# ~30 GB free disk. It runs, but see the README for realistic token rates.
#
set -Eeuo pipefail

readonly SCRIPT_VERSION="1.2.0"
# Default model chosen to fit a 14 GB disk budget:
#   model 7.9 GB + image 0.89 + CT OS ~2 + build cache ~1.5 = ~12.3 GB
# Leaves ~1.7 GB headroom. qwen3-coder-q3 (13.8 GB) does NOT fit 14 GB - use
# --catalog qwen3-coder-q3 on a host with ~20 GB free instead.
readonly DEFAULT_CATALOG_ID="bonsai-27b"        # colibri catalog id
readonly DEFAULT_MODEL_LABEL="ternary-bonsai-2.5-27b"
readonly DEFAULT_MIN_DISK_GB=16
readonly MIN_RAM_GB=12
readonly REPO_URL="https://github.com/JustVugg/colibri.git"
readonly IMAGE="colibri-qwen3-coder:local"

# ---------------------------------------------------------------- presentation
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'
else
  C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""
fi

log()  { printf '%s\n' "${C_BLU}==>${C_RESET} ${C_BOLD}$*${C_RESET}"; }
info() { printf '%s\n' "    $*"; }
ok()   { printf '%s\n' "    ${C_GRN}OK${C_RESET}   $*"; }
warn() { printf '%s\n' "    ${C_YEL}WARN${C_RESET} $*" >&2; }
die()  { printf '%s\n' "${C_RED}ERROR${C_RESET} $*" >&2; exit 1; }

on_err() {
  local code=$? line=$1
  printf '\n%s\n' "${C_RED}Install failed${C_RESET} at line ${line} (exit ${code})." >&2
  printf '%s\n' "Nothing was left half-started. Re-run to resume, or ./install.sh --check" >&2
  exit "$code"
}
trap 'on_err $LINENO' ERR

# ------------------------------------------------------------------- arguments
CATALOG_ID="$DEFAULT_CATALOG_ID"
MODEL_LABEL="$DEFAULT_MODEL_LABEL"
MIN_DISK_GB="$DEFAULT_MIN_DISK_GB"
API_PORT=8000
UI_PORT=8790
THREADS=""
RAM_BUDGET=0            # 0 = engine auto
API_KEY=""
AUTH_MODE="auto"        # auto = generate a key, off = explicit opt-out
CORS_ORIGIN="*"
ALLOWED_HOST=""
COLI_MODE="web"
ARCH="x86-64-v3"
KV_SLOTS=1
MAX_QUEUE=1             # a second request queues rather than fighting for cores
QUEUE_TIMEOUT=120

MODEL_SUBDIR=""
INSTALL_DOCKER=1        # one-shot by default; --no-install-docker opts out
DO_CHECK=0
DO_REBUILD=0
DO_UPDATE=0
DO_DOWNLOAD=1
DO_DOWN=0

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Model
  --catalog ID       colibri catalog id to download (default: bonsai-27b)
  --label NAME       model id reported by the API
  --models-dir DIR   where the model is stored (default: ./models)
  --min-disk N       required free GB on the model's filesystem (default: 16)
  --skip-download    assume the model is already in --models-dir

Network
  --api-port N       host port for the OpenAI API (default: 8000)
  --ui-port N        host port for the chat UI  (default: 8790)
  --serve-only       API only, do not start the chat UI
  --cors-origin O    CORS origin(s), default '*' (any origin)
  --api-key KEY      require this bearer token (default: auto-generated)
  --no-auth          disable authentication entirely (open API)
  --allowed-host H   comma-separated Host headers to trust, e.g.
                     192.168.1.50,colibri.lan. Omit = '*' (guard disabled).

Performance
  --threads N        OpenMP threads (default: physical cores)
  --ram N            RAM budget in GB for the expert set (default: 0 = auto)

Lifecycle
  --check            print a machine report and exit
  --no-install-docker do not install Docker; fail if it is missing
  --rebuild          force a Docker image rebuild
  --update           git pull the engine sources, then rebuild
  --down             stop and remove the container, keep model and image
  -h, --help         this text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --catalog)        CATALOG_ID="${2:?}"; shift 2 ;;
    --label)          MODEL_LABEL="${2:?}"; shift 2 ;;
    --models-dir)     MODELS_DIR="${2:?}"; shift 2 ;;
    --min-disk)       MIN_DISK_GB="${2:?}"; shift 2 ;;
    --api-port)       API_PORT="${2:?}"; shift 2 ;;
    --ui-port)        UI_PORT="${2:?}"; shift 2 ;;
    --serve-only)     COLI_MODE="serve"; shift ;;
    --cors-origin)    CORS_ORIGIN="${2:?}"; shift 2 ;;
    --api-key)        API_KEY="${2:?}"; AUTH_MODE="set"; shift 2 ;;
    --no-auth)        AUTH_MODE="off"; shift ;;
    --allowed-host)   ALLOWED_HOST="${2:?}"; shift 2 ;;
    --threads)        THREADS="${2:?}"; shift 2 ;;
    --ram)            RAM_BUDGET="${2:?}"; shift 2 ;;
    --arch)           ARCH="${2:?}"; shift 2 ;;
    --check)          DO_CHECK=1; shift ;;
    --rebuild)        DO_REBUILD=1; shift ;;
    --update)         DO_UPDATE=1; DO_REBUILD=1; shift ;;
    --skip-download)  DO_DOWNLOAD=0; shift ;;
    --install-docker) INSTALL_DOCKER=1; shift ;;
    --no-install-docker) INSTALL_DOCKER=0; shift ;;
    --down)           DO_DOWN=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown option: $1 (try --help)" ;;
  esac
done

# ------------------------------------------------------------------- locations
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

MODELS_DIR="${MODELS_DIR:-$SCRIPT_DIR/models}"
STATE_DIR="$SCRIPT_DIR/state"
VENDOR_DIR="$SCRIPT_DIR/vendor/colibri"
ENV_FILE="$SCRIPT_DIR/.env"

# ------------------------------------------------------------ docker discovery
DC=""

# Installs Docker from Docker's own apt repository - not get.docker.com, which
# is a convenience script Docker explicitly does not recommend for servers.
# Distro-agnostic across Ubuntu and Debian; both are supported by that repo.
install_docker() {
  log "Installing Docker Engine (this is the only step that touches the host)"
  [[ "$(id -u)" -eq 0 ]] \
    || die "installing Docker needs root. Re-run as: sudo ./install.sh   (or pass --no-install-docker if it is already installed)"
  command -v apt-get >/dev/null 2>&1 \
    || die "this host has no apt. Install Docker manually: https://docs.docker.com/engine/install/"

  local id codename arch
  # shellcheck disable=SC1091
  . /etc/os-release
  id="${ID:-ubuntu}"
  codename="${VERSION_CODENAME:-}"
  arch="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
  [[ -n "$codename" ]] || die "cannot read VERSION_CODENAME from /etc/os-release"

  case "$id" in
    ubuntu|debian) : ;;
    *) die "unsupported distro '${id}'. Install Docker manually, then re-run without --install-docker." ;;
  esac

  info "repo: download.docker.com/linux/${id} ${codename} ${arch}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  # git is here too: the host copy is faster than the container fallback in
  # fetch_sources, and --update needs it to pull the engine later.
  apt-get install -y -qq ca-certificates curl gnupg git >/dev/null

  install -m 0755 -d /etc/apt/keyrings
  if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
    curl -fsSL "https://download.docker.com/linux/${id}/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
  fi

  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
    "$arch" "$id" "$codename" > /etc/apt/sources.list.d/docker.list

  apt-get update -qq
  apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin >/dev/null

  # Inside an unprivileged LXC, systemctl can be unavailable; fall back.
  systemctl enable --now docker >/dev/null 2>&1 \
    || service docker start >/dev/null 2>&1 \
    || warn "could not start the Docker service automatically - start it manually"

  ok "docker installed: $(docker --version 2>/dev/null)"
}

detect_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    # --check promises to change nothing, so it must never trigger an apt
    # install. Report what a real run would do instead.
    if [[ "$DO_CHECK" -eq 1 ]]; then
      die "docker is not installed. A normal run would install it automatically; --check makes no changes."
    fi
    if [[ "$INSTALL_DOCKER" -eq 1 ]]; then
      install_docker
    else
      die "docker is not installed and --no-install-docker was given. Install it: https://docs.docker.com/engine/install/"
    fi
  fi

  # Daemon not up yet is a different failure from "not installed", and the
  # fix is different too - say which one it is.
  if ! docker info >/dev/null 2>&1; then
    if [[ "$INSTALL_DOCKER" -eq 1 ]]; then
      systemctl start docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
      sleep 2
    fi
    docker info >/dev/null 2>&1 \
      || die "docker is installed but the daemon is unreachable. Try: systemctl start docker  (or check 'docker info' for the real error)"
  fi

  if docker compose version >/dev/null 2>&1; then
    DC="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    DC="docker-compose"
  else
    die "docker compose plugin is missing. Install docker-compose-plugin, or docker-compose v1."
  fi
  ok "docker present, using: ${DC}"
}

# ------------------------------------------------------------- machine probing
mem_total_gb() {
  awk '/^MemTotal:/ {printf "%d", $2/1024/1024}' /proc/meminfo
}

free_disk_gb() {
  df -Pk "$1" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1024/1024}'
}

physical_cores() {
  local n
  # `lscpu -p=Core,Socket` emits one row per LOGICAL cpu. Sorting and
  # de-duplicating the (core,socket) pairs is what yields physical cores -
  # without `sort -u` a 4C/8T i7 reports 8, and oversubscribing hyperthreads
  # makes decode slower because it is memory-bandwidth-bound.
  n=$(lscpu -p=Core,Socket 2>/dev/null | grep -v '^#' | sort -u | wc -l || true)
  if [[ -z "${n:-}" || "${n:-0}" -le 0 ]]; then n=$(nproc 2>/dev/null || echo 1); fi
  printf '%s' "$n"
}

port_in_use() {
  local p="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -ltnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}\$"
  elif command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}\$"
  else
    return 1   # cannot check; assume free and let bind fail loudly
  fi
}

# Is this port published by OUR container? Re-running the installer on an
# already-deployed stack always hit "port already in use", because the previous
# container is still holding it - which is not a conflict at all, it is the
# thing we are about to recreate.
port_held_by_us() {
  local p="$1"
  docker port colibri-qwen3-coder 2>/dev/null | grep -qE "[:.]${p}\$"
}

require_port() {
  local p="$1"
  if ! port_in_use "$p"; then
    ok "port ${p} free"
  elif port_held_by_us "$p"; then
    info "port ${p} is held by the existing container - it will be recreated"
  else
    die "port ${p} is in use by another process. Stop it, or choose another with --api-port / --ui-port"
  fi
}

cpu_has() { grep -qw -- "$1" /proc/cpuinfo; }

# Convert an MSYS/Cygwin path (/c/Users/x) into the form the Docker daemon
# understands (C:/Users/x). Verified on Docker Desktop: binding /c/Users/... as
# a volume source silently mounts an empty directory - the container sees no
# files and the model "disappears". No-op on Linux, where cygpath is absent.
to_host_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m -- "$p"
  else
    printf '%s' "$p"
  fi
}

machine_report() {
  local ram disk cores disk_target
  ram=$(mem_total_gb); cores=$(physical_cores)

  # Measure the filesystem that will actually hold the MODEL, not the one the
  # repo happens to live on. With --models-dir on a separate pool or a Proxmox
  # bind mount, checking the repo's filesystem rejects a perfectly valid setup.
  disk_target="$MODELS_DIR"
  while [[ ! -d "$disk_target" && "$disk_target" != "/" ]]; do
    disk_target="$(dirname -- "$disk_target")"
  done
  [[ -d "$disk_target" ]] || disk_target="$SCRIPT_DIR"
  disk=$(free_disk_gb "$disk_target")

  log "Machine report"
  info "CPU        : $(awk -F': ' '/model name/{print $2; exit}' /proc/cpuinfo 2>/dev/null || echo unknown)"
  info "Cores      : ${cores} physical / $(nproc) logical"
  info "RAM        : ${ram} GB"
  info "Free disk  : ${disk} GB at ${disk_target}"
  info "Model      : ${CATALOG_ID} (needs ~${MIN_DISK_GB} GB free there)"
  info "Docker     : $(docker --version 2>/dev/null | cut -d, -f1)"
  info "Compose    : $(${DC:-docker compose} version 2>/dev/null | head -n1)"
  printf '\n'

  # AVX2 is the floor for the x86-64-v3 build. Without it the binary SIGILLs.
  local missing=()
  for flag in avx2 fma bmi1 bmi2; do
    cpu_has "$flag" || missing+=("$flag")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "CPU lacks: ${missing[*]} - x86-64-v3 will crash with SIGILL."
    warn "Re-run with --arch x86-64 to build a baseline (slower) engine."
  else
    ok "CPU supports AVX2 + FMA + BMI2 (x86-64-v3)"
  fi

  [[ "$ram"  -ge "$MIN_RAM_GB"  ]] && ok "RAM ${ram} GB >= ${MIN_RAM_GB} GB" \
                                   || warn "RAM ${ram} GB is below the ${MIN_RAM_GB} GB recommendation"
  [[ "$disk" -ge "$MIN_DISK_GB" ]] && ok "Disk ${disk} GB >= ${MIN_DISK_GB} GB" \
                                   || die  "Need ${MIN_DISK_GB} GB free at ${disk_target}, found ${disk}. Free space, use --models-dir on a bigger filesystem, or pick a smaller --catalog."
}

preflight() {
  log "Pre-flight checks"
  detect_docker
  machine_report

  require_port "$API_PORT"
  # Checked unconditionally: compose always publishes the UI port, so a
  # collision fails `up` even in --serve-only mode.
  require_port "$UI_PORT"

  if [[ -z "$THREADS" ]]; then
    THREADS=$(physical_cores)
  fi
  ok "OpenMP threads: ${THREADS}"

  # --check must not touch the machine, so directory creation is conditional.
  if [[ "$DO_CHECK" -eq 1 ]]; then
    info "models would be: ${MODELS_DIR} (not created; --check)"
    return 0
  fi
  mkdir -p "$MODELS_DIR" "$STATE_DIR"
  MODELS_DIR="$(cd -- "$MODELS_DIR" && pwd)"
  ok "models: ${MODELS_DIR}"
}

# --------------------------------------------------------------- engine sources
fetch_sources() {
  log "Fetching engine sources"
  if [[ -d "$VENDOR_DIR/.git" ]]; then
    if [[ "$DO_UPDATE" -eq 1 ]]; then
      info "git pull in ${VENDOR_DIR}"
      git -C "$VENDOR_DIR" pull --ff-only
    else
      info "already cloned (use --update to pull)"
    fi
  else
    mkdir -p "$(dirname "$VENDOR_DIR")"
    if command -v git >/dev/null 2>&1; then
      git clone --depth 1 "$REPO_URL" "$VENDOR_DIR"
    else
      # No git on the host: let the container do it, then copy the tree out.
      info "git missing on host - fetching inside a throwaway container"
      docker run --rm -v "$(dirname "$VENDOR_DIR"):/out" debian:stable-slim \
        sh -c 'apt-get update -qq && apt-get install -y -qq --no-install-recommends git ca-certificates >/dev/null && git clone --depth 1 '"$REPO_URL"' /out/colibri'
    fi
  fi

  [[ -f "$VENDOR_DIR/c/Makefile" ]] || die "source tree looks wrong: no c/Makefile in ${VENDOR_DIR}"
  ok "sources at ${VENDOR_DIR}"
}

# ------------------------------------------------------------------ image build
build_image() {
  # Always invoke the build. With BuildKit this is a cache lookup when nothing
  # changed - a couple of seconds - and it removes an entire class of bug: the
  # old "image already exists, skip" shortcut kept a STALE image after the
  # Dockerfile, entrypoint.sh or scripts/patch-ui-key.py changed. That is how a
  # fix could be pulled, ./install.sh re-run, and the container still behave the
  # old way. --rebuild additionally disables the cache (forces the C recompile).
  log "Building Docker image (cached layers are reused; a cold build takes minutes)"
  local cache=()
  [[ "$DO_REBUILD" -eq 1 ]] && cache=(--no-cache)
  DOCKER_BUILDKIT=1 docker build \
    ${cache[@]+"${cache[@]}"} \
    --build-arg "ARCH=${ARCH}" \
    --tag "$IMAGE" \
    --file Dockerfile \
    .
  ok "image ${IMAGE} ready"
}

# ---------------------------------------------------------------- model download
# A colibri snapshot dir holds config.json or a .colibri marker. Presence alone
# is not enough: an interrupted download leaves the marker with no shards, and
# treating that as "already present" produces a container that fails at load.
# So the directory must also measure a plausible size for a 13.8 GB model.
readonly MIN_MODEL_MB=1000

detect_model_subdir() {
  local d mb
  for d in "$MODELS_DIR"/*/; do
    [[ -d "$d" ]] || continue
    [[ -f "$d/config.json" || -d "$d/.colibri" || -f "$d/model_index.json" ]] || continue
    mb=$(du -sm -- "$d" 2>/dev/null | awk '{print $1}')
    if [[ -n "${mb:-}" && "$mb" -ge "$MIN_MODEL_MB" ]]; then
      basename -- "$d"; return 0
    fi
    warn "ignoring incomplete snapshot $(basename -- "$d") (${mb:-?} MB < ${MIN_MODEL_MB} MB)"
  done
  return 1
}

download_model() {
  log "Model: ${CATALOG_ID}"

  if [[ "$DO_DOWNLOAD" -eq 0 ]]; then
    info "download skipped (--skip-download)"
    MODEL_SUBDIR="${MODEL_SUBDIR:-$(detect_model_subdir || true)}"
  elif MODEL_SUBDIR=$(detect_model_subdir); then
    ok "already present: ${MODEL_SUBDIR}"
  else
    info "downloading ~14 GB into ${MODELS_DIR}"
    info "resumable; if it dies, just run this script again"
    # -it only when there is a terminal. Under cron/CI/`curl | bash` there is
    # no TTY and `docker run -it` dies with "the input device is not a TTY",
    # which would defeat the point of an unattended installer.
    local tty=(-i); [[ -t 0 ]] && tty=(-it)
    # Run as the INVOKING user, not root: files land owned by whoever will
    # need to read them, and a non-root install never creates root-owned
    # files it cannot later chmod.
    docker run --rm "${tty[@]}" \
      --user "$(id -u):$(id -g)" \
      -v "$(to_host_path "$MODELS_DIR"):/model" \
      -v "$(to_host_path "$STATE_DIR"):/home/colibri/.local/share/colibri" \
      -e COLI_ALLOW_INSECURE_BIND=1 \
      -e HOME=/tmp \
      "$IMAGE" \
      setup --model "$CATALOG_ID" --backend cpu --no-gpu \
            --dir /model --no-start --yes
    MODEL_SUBDIR=$(detect_model_subdir) || die "download finished but no usable snapshot found in ${MODELS_DIR}"
    ok "downloaded: ${MODEL_SUBDIR}"
  fi

  [[ -n "${MODEL_SUBDIR:-}" ]] || die "no usable model snapshot in ${MODELS_DIR} - drop --skip-download, or put the model there"

  # The serve container runs as uid 1000 and must read every shard.
  if [[ "$(id -u)" -eq 0 ]]; then
    chown -R 1000:1000 "$MODELS_DIR" "$STATE_DIR" 2>/dev/null || true
  else
    chmod -R a+rX "$MODELS_DIR" 2>/dev/null \
      || warn "could not widen permissions on ${MODELS_DIR} (not the owner?). If the container cannot read the model: sudo chown -R 1000:1000 ${MODELS_DIR}"
  fi
  ok "model readable by container uid 1000"

  # uid 1000 must WRITE state (usage history = your prompts and file paths).
  # 0700, not a+rwX: this directory is not secret-free, it is a transcript log.
  if [[ "$(id -u)" -eq 0 ]]; then
    chown -R 1000:1000 "$STATE_DIR" 2>/dev/null || true
    chmod -R 0700 "$STATE_DIR" 2>/dev/null || true
  elif [[ "$(id -u)" -eq 1000 ]]; then
    chmod -R 0700 "$STATE_DIR" 2>/dev/null || true
  else
    warn "state dir is owned by uid $(id -u) but the container runs as 1000."
    warn "If it cannot write state, run: sudo chown -R 1000:1000 ${STATE_DIR}"
    chmod -R 0700 "$STATE_DIR" 2>/dev/null || true
  fi
}

# ------------------------------------------------------------------- env writing
gen_key() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24
  else
    od -An -tx1 -N24 /dev/urandom | tr -d ' \n'
  fi
}

# Auth defaults ON. An API key does not stop you calling from another PC - it
# stops every *other* machine and every website on the LAN from doing so, which
# is the actual threat. --no-auth is there for anyone who wants it open.
resolve_auth() {
  case "$AUTH_MODE" in
    off)
      API_KEY=""
      warn "authentication DISABLED on request - any host reaching port ${API_PORT} gets this CPU"
      ;;
    set)
      [[ -n "$API_KEY" ]] || die "--api-key was given but empty; use --no-auth to disable auth instead"
      ;;
    auto)
      # Reuse the key already in .env. Generating a fresh one on every re-run
      # would silently rotate the credential and break every configured client.
      if [[ -f "$ENV_FILE" ]]; then
        API_KEY=$(sed -n "s/^API_KEY='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" "$ENV_FILE" | head -n1)
      fi
      if [[ -n "${API_KEY:-}" ]]; then
        log "Auth"
        info "reusing the existing API key from .env"
      else
        API_KEY=$(gen_key)
        log "Auth"
        info "generated an API key (pass --no-auth to disable, --api-key to choose your own)"
      fi
      ;;
    *)
      die "internal: bad AUTH_MODE '${AUTH_MODE}'"
      ;;
  esac

  if [[ -n "$API_KEY" ]]; then
    # .env cannot encode quotes or newlines, and compose re-expands '$'. Keep
    # the key to an alphabet that survives both parsers intact.
    [[ "$API_KEY" =~ ^[A-Za-z0-9._~+/=-]+$ ]] \
      || die "API key may only use A-Z a-z 0-9 . _ ~ + / = - (a quote, space or \$ would corrupt .env)"
  fi
}

# Values are emitted single-quoted with a compose-compatible escape, so a key
# containing $, #, spaces or " survives the .env parser and compose's own
# ${VAR} interpolation. A single quote inside a value is the one thing compose
# cannot express, so that is rejected up front.
env_quote() {
  local v="$1"
  case "$v" in
    *\'*) die "value contains a single quote, which .env cannot encode: ${v}" ;;
    *$'\n'*) die "value contains a newline: ${v}" ;;
  esac
  printf "'%s'" "$v"
}

write_env() {
  log "Writing ${ENV_FILE}"
  local tmp; tmp=$(mktemp)
  {
    printf '# Generated by install.sh %s on %s\n' "$SCRIPT_VERSION" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '# Safe to edit by hand; re-running install.sh rewrites it.\n'
    printf 'MODEL_SUBDIR=%s\n'   "$(env_quote "$MODEL_SUBDIR")"
    printf 'MODEL_ID=%s\n'       "$(env_quote "$MODEL_LABEL")"
    printf 'MODELS_DIR=%s\n'     "$(env_quote "$(to_host_path "$MODELS_DIR")")"
    printf 'STATE_DIR=%s\n'      "$(env_quote "$(to_host_path "$STATE_DIR")")"
    printf 'API_PORT=%s\n'       "$API_PORT"
    printf 'UI_PORT=%s\n'        "$UI_PORT"
    printf 'COLI_MODE=%s\n'      "$(env_quote "$COLI_MODE")"
    printf 'THREADS=%s\n'        "$(env_quote "$THREADS")"
    printf 'COLI_RAM=%s\n'       "$RAM_BUDGET"
    printf 'KV_SLOTS=%s\n'       "$KV_SLOTS"
    printf 'MAX_QUEUE=%s\n'      "$MAX_QUEUE"
    printf 'QUEUE_TIMEOUT=%s\n'  "$QUEUE_TIMEOUT"
    printf 'CORS_ORIGIN=%s\n'    "$(env_quote "$CORS_ORIGIN")"
    printf 'ALLOWED_HOST=%s\n'   "$(env_quote "$ALLOWED_HOST")"
    printf 'API_KEY=%s\n'        "$(env_quote "$API_KEY")"
    printf 'COLI_ARCH=%s\n'      "$(env_quote "$ARCH")"
  } >"$tmp"
  chmod 600 "$tmp"          # may contain an API key
  mv "$tmp" "$ENV_FILE"
  ok "configuration written"
}

# ---------------------------------------------------------------------- runtime
compose_up() {
  log "Starting container"
  # shellcheck disable=SC2086
  $DC --env-file "$ENV_FILE" up -d --no-build

  # `up -d` recreates a container whose image changed, but it decides that from
  # the compose file and the image tag. If the tag was rebuilt underneath a
  # running container and compose did not notice, the old container keeps
  # serving the old code - so compare the image IDs and force it if they differ.
  local running image_id
  running=$(docker inspect -f '{{.Image}}' colibri-qwen3-coder 2>/dev/null || true)
  image_id=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
  if [[ -n "$running" && -n "$image_id" && "$running" != "$image_id" ]]; then
    info "running container predates the current image - recreating"
    # shellcheck disable=SC2086
    $DC --env-file "$ENV_FILE" up -d --no-build --force-recreate
  fi

  ok "container started"
}

wait_healthy() {
  log "Waiting for the model to load (15 GB from disk; up to 5 minutes)"
  local i url state
  url="http://127.0.0.1:${API_PORT}/health"
  local auth=()
  # If /health sits behind the bearer token, probing without it loops for the
  # full 5 minutes and then reports a misleading timeout.
  [[ -n "$API_KEY" ]] && auth=(-H "Authorization: Bearer ${API_KEY}")

  for i in $(seq 1 100); do
    if command -v curl >/dev/null 2>&1; then
      curl -fsS --max-time 2 ${auth[@]+"${auth[@]}"} "$url" >/dev/null 2>&1 \
        && { ok "API healthy after ~$((i*3))s"; return 0; }
    else
      (exec 3<>"/dev/tcp/127.0.0.1/${API_PORT}") >/dev/null 2>&1 \
        && { ok "port open after ~$((i*3))s"; return 0; }
    fi

    # `docker ps` still lists a crash-looping container (restart: unless-stopped
    # shows it as "Restarting"), so grepping it cannot detect failure - that
    # would burn the full 5 minutes and then blame a timeout. Inspect instead.
    state=$(docker inspect -f '{{.State.Status}}' colibri-qwen3-coder 2>/dev/null || echo gone)
    case "$state" in
      running|created|restarting) : ;;
      *)
        printf '\n'; docker logs --tail 40 colibri-qwen3-coder 2>&1 >&2 || true
        die "container is '${state}' during startup - see the log above"
        ;;
    esac
    sleep 3
  done
  printf '\n'; docker logs --tail 60 colibri-qwen3-coder 2>&1 >&2 || true
  die "API did not become healthy in 5 minutes. Log above. Try: docker compose logs -f"
}

smoke_test() {
  log "Smoke test"
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl not installed on the host - skipping smoke test"
    return 0
  fi

  # ${auth[@]+...} rather than ${auth[@]}: expanding an empty array under
  # `set -u` is an "unbound variable" error on bash < 4.4.
  local auth=()
  [[ -n "$API_KEY" ]] && auth=(-H "Authorization: Bearer ${API_KEY}")
  local base="http://127.0.0.1:${API_PORT}"

  # 1. /v1/models - this is what the chat UI reads to populate its model picker.
  # An empty list means the UI shows no model even though the API answers, so
  # check it explicitly rather than assuming a 200 means "working".
  local models
  if models=$(curl -fsS --max-time 15 ${auth[@]+"${auth[@]}"} "$base/v1/models" 2>&1); then
    if printf '%s' "$models" | grep -q '"id"'; then
      ok "GET /v1/models lists a model"
    else
      warn "GET /v1/models returned no model - the chat UI will show none."
      info "$(printf '%s' "$models" | head -c 240)"
    fi
  else
    warn "/v1/models failed: $(printf '%s' "$models" | head -c 200)"
  fi

  # 2. The same call THROUGH THE CHAT UI, sending no credentials - exactly what a
  # browser does. This is not redundant with step 1: it exercises the UI's proxy
  # hop, and because it arrives through Docker's port mapping the container sees a
  # non-loopback peer, which is precisely what a Cloudflare tunnel or a reverse
  # proxy looks like. This is the probe that catches a UI reporting "No model,
  # engine not reachable" while curl against :8000 works perfectly.
  if [[ "$COLI_MODE" == "web" ]]; then
    local viaui="" rc=1 i
    for i in $(seq 1 10); do
      viaui=$(curl -fsS --max-time 5 "http://127.0.0.1:${UI_PORT}/v1/models" 2>&1) \
        && { rc=0; break; }
      sleep 2
    done
    if [[ "$rc" -eq 0 ]] && printf '%s' "$viaui" | grep -q '"id"'; then
      ok "chat UI proxy reaches the gateway and lists a model"
    elif [[ "$rc" -eq 0 ]]; then
      warn "the chat UI proxy answered, but listed no model:"
      info "$(printf '%s' "$viaui" | head -c 240)"
      warn "The page will show 'No model / engine not reachable'."
      warn "Rebuild so the key-injection patch lands: ./install.sh --rebuild"
    else
      warn "no chat UI answering on :${UI_PORT} (COLI_MODE=${COLI_MODE})"
      info "$(printf '%s' "$viaui" | head -c 200)"
    fi
  fi

  # 3. Completion. 128 tokens, not 16: this is a reasoning model, so it emits
  # reasoning_content first and a 16-token budget is consumed entirely by
  # thinking - "content" comes back empty and a healthy model looks broken.
  local body out
  body='{"model":"'"${MODEL_LABEL}"'","messages":[{"role":"user","content":"Reply with exactly: ready"}],"max_tokens":128,"stream":false}'
  if out=$(curl -fsS --max-time 300 "$base/v1/chat/completions" \
        -H 'Content-Type: application/json' ${auth[@]+"${auth[@]}"} -d "$body" 2>&1); then
    if printf '%s' "$out" | grep -qE '"(content|reasoning_content)":"[^"]+"'; then
      ok "model generated tokens"
      info "$(printf '%s' "$out" | head -c 300)"
    else
      warn "completion returned HTTP 200 but no text at all:"
      info "$(printf '%s' "$out" | head -c 300)"
    fi
  else
    warn "completion call failed (the API is up, generation may just be slow):"
    printf '    %s\n' "$out" >&2
  fi

  # CORS is the whole point of this deployment - verify the header is emitted.
  # A HEAD request with no Origin header proves nothing: a server only emits
  # Access-Control-Allow-Origin when an Origin is present, so checking without
  # one produces a guaranteed false negative on a perfectly working deploy.
  if curl -sS -o /dev/null -D- --max-time 5 \
        -H 'Origin: http://probe.invalid' \
        ${auth[@]+"${auth[@]}"} \
        "http://127.0.0.1:${API_PORT}/health" 2>/dev/null \
       | grep -qi '^access-control-allow-origin'; then
    ok "CORS header emitted for a foreign Origin"
  else
    warn "no Access-Control-Allow-Origin for a foreign Origin."
    warn "Set CORS_ORIGIN in .env, then: docker compose up -d --force-recreate"
  fi
}

print_summary() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1); exit}')
  ip="${ip:-<server-ip>}"

  printf '\n%s\n' "${C_GRN}${C_BOLD}Colibri is running.${C_RESET}"
  printf '\n%s\n' "${C_BOLD}Endpoints${C_RESET}"
  printf '  API (OpenAI)  http://%s:%s/v1\n' "$ip" "$API_PORT"
  printf '  API (local)   http://127.0.0.1:%s/v1\n' "$API_PORT"
  [[ "$COLI_MODE" == "web" ]] && printf '  Chat UI       http://%s:%s\n' "$ip" "$UI_PORT"
  printf '  Model id      %s\n' "$MODEL_LABEL"

  printf '\n%s\n' "${C_BOLD}Call it from another PC${C_RESET}"
  if [[ -n "$API_KEY" ]]; then
    printf '  export COLI_KEY=%s\n' "$API_KEY"
    printf '  curl http://%s:%s/v1/chat/completions \\\n' "$ip" "$API_PORT"
    printf '    -H "Authorization: Bearer $COLI_KEY" \\\n'
    printf '    -H "Content-Type: application/json" \\\n'
  else
    printf '  curl http://%s:%s/v1/chat/completions \\\n' "$ip" "$API_PORT"
    printf '    -H "Content-Type: application/json" \\\n'
  fi
  printf '    -d '"'"'{"model":"%s","messages":[{"role":"user","content":"hello"}]}'"'"'\n' "$MODEL_LABEL"

  printf '\n%s\n' "${C_BOLD}Day to day${C_RESET}"
  printf '  docker compose logs -f          follow logs\n'
  printf '  docker compose restart          restart\n'
  printf '  ./install.sh --down             stop and remove\n'
  printf '  ./install.sh --rebuild          rebuild after --update\n'

  if [[ -z "$API_KEY" ]]; then
    printf '\n%s\n' "${C_YEL}${C_BOLD}Security${C_RESET}"
    printf '  The API has NO authentication and CORS is open to any origin.\n'
    printf '  Anyone who can reach port %s can use this machine, and any\n' "$API_PORT"
    printf '  website a browser on your LAN visits can call it too.\n'
    printf '  To close it:  ./install.sh   (a key is generated by default)\n'
  fi
  printf '\n'
}

do_down() {
  log "Stopping"
  # shellcheck disable=SC2086
  $DC --env-file "$ENV_FILE" down 2>/dev/null || $DC down 2>/dev/null || true
  ok "container removed (model in ${MODELS_DIR} and the image are kept)"
  exit 0
}

# ------------------------------------------------------------------------ main
main() {
  log "colibri + ${CATALOG_ID} :: installer ${SCRIPT_VERSION}"

  if [[ "$DO_DOWN" -eq 1 ]]; then do_down; fi

  preflight
  if [[ "$DO_CHECK" -eq 1 ]]; then
    log "Check complete - nothing was changed."
    exit 0
  fi

  fetch_sources
  build_image
  download_model
  resolve_auth
  write_env
  compose_up
  wait_healthy
  smoke_test
  print_summary
}

main "$@"
