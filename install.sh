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

readonly SCRIPT_VERSION="1.4.4"
# Default model: Ternary-Bonsai-2-9B Q2_0.
#   model 2.56 GB + image 0.89 + CT OS ~2 + build cache ~1.5 = ~7 GB, so 8 GB
#   of free disk is enough and 14 GB leaves real room.
#   Upstream: 4 GB RAM minimum, 6 GB comfortable; 21.6-23.3 tok/s on a CPU.
# bonsai-27b (7.9 GB, 10/12 GB RAM, ~7 tok/s) still works via --catalog; it is
# no longer the default because the 9B fits this box with room to spare.
readonly DEFAULT_CATALOG_ID="bonsai-9b"         # colibri catalog id
readonly DEFAULT_MODEL_LABEL="ternary-bonsai-2-9b"
readonly DEFAULT_MIN_DISK_GB=8
readonly MIN_RAM_GB=6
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
# The chat UI's own login. Separate from the API key on purpose: the key is a
# machine credential that the UI proxy injects server-side, the login is what a
# human types. Sharing one secret would mean handing out API access to log in.
UI_USER="admin"
UI_PASSWORD=""
UI_AUTH_MODE="auto"     # auto = generate a login, off = leave the UI open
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
DO_KEEP_MODELS=0        # 0 = delete snapshots that are not the one being installed

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Model
  --catalog ID       colibri catalog id to download (default: bonsai-9b)
  --label NAME       model id reported by the API
  --models-dir DIR   where the model is stored (default: ./models)
  --min-disk N       required free GB on the model's filesystem (default: 8)
  --skip-download    assume the model is already in --models-dir
  --keep-models      do NOT delete snapshots of other models in --models-dir.
                     By default every model there that is not the one being
                     installed is removed, with its size printed first - on a
                     14 GB disk the old snapshot has to go for the new one to
                     fit. --check never deletes anything.

Network
  --api-port N       host port for the OpenAI API (default: 8000)
  --ui-port N        host port for the chat UI  (default: 8790)
  --serve-only       API only, do not start the chat UI
  --cors-origin O    CORS origin(s), default '*' (any origin)
  --api-key KEY      require this bearer token (default: auto-generated)
  --no-auth          disable authentication entirely (open API)
  --allowed-host H   comma-separated Host headers to trust, e.g.
                     192.168.1.50,colibri.lan. Omit = '*' (guard disabled).

Chat UI login
  --ui-user NAME     login username for the chat UI (default: admin)
  --ui-password PW   login password (default: auto-generated, kept in .env)
  --no-ui-auth       leave the chat UI open to anyone who can reach it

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
    --ui-user)        UI_USER="${2:?}"; shift 2 ;;
    --ui-password)    UI_PASSWORD="${2:?}"; UI_AUTH_MODE="set"; shift 2 ;;
    --no-ui-auth)     UI_AUTH_MODE="off"; shift ;;
    --allowed-host)   ALLOWED_HOST="${2:?}"; shift 2 ;;
    --threads)        THREADS="${2:?}"; shift 2 ;;
    --ram)            RAM_BUDGET="${2:?}"; shift 2 ;;
    --arch)           ARCH="${2:?}"; shift 2 ;;
    --check)          DO_CHECK=1; shift ;;
    --rebuild)        DO_REBUILD=1; shift ;;
    --update)         DO_UPDATE=1; DO_REBUILD=1; shift ;;
    --skip-download)  DO_DOWNLOAD=0; shift ;;
    --keep-models)    DO_KEEP_MODELS=1; shift ;;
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
CADDY_DIR="$SCRIPT_DIR/caddy"

# The `ui` compose profile (the login proxy) is activated only when there is a
# UI to protect. Keeping it out of serve-only runs means no container holding a
# port and answering 502.
DC_PROFILE=()
[[ "$COLI_MODE" == "web" ]] && DC_PROFILE=(--profile ui)

# One place that knows how to call compose, so the profile can never be
# forgotten on `up` but remembered on `down` (which would orphan the proxy).
dc() {
  # shellcheck disable=SC2086
  $DC ${DC_PROFILE[@]+"${DC_PROFILE[@]}"} --env-file "$ENV_FILE" "$@"
}

# docker, with Git Bash's argument rewriting switched off.
#
# MSYS rewrites any argument that looks like a POSIX path into a Windows path
# before a native binary sees it. Helpful for host paths, catastrophic for
# container paths: `-v host:/etc/caddy/Caddyfile:ro` reached Docker as
# `-v host:C:/Program Files/Git/etc/caddy/Caddyfile:ro`, and Caddy reported the
# config file as missing while the file sat right there. Both variables are
# simply unset on Linux, so this is a no-op on the target host.
dk() {
  MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' docker "$@"
}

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
  local p="$1" c
  # Two containers can publish ports now: the engine and the UI login proxy.
  for c in colibri-qwen3-coder colibri-ui-auth; do
    docker port "$c" 2>/dev/null | grep -qE "[:.]${p}\$" && return 0
  done
  return 1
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

  # Count what the prune will free before judging the disk. A box holding an
  # 8 GB model that is about to be replaced has ample room for a 2.6 GB one;
  # measuring free space alone would reject that install, and it is exactly the
  # situation this script creates when you switch models.
  local reclaim effective
  reclaim=$(reclaimable_mb)
  effective="$disk"
  if [[ "${reclaim:-0}" -gt 0 ]]; then
    effective=$((disk + reclaim / 1024))
    info "Reclaimable: ~$((reclaim / 1024)) GB (the previous model is removed before the download)"
  fi

  [[ "$effective" -ge "$MIN_DISK_GB" ]] \
    && ok "Disk ${effective} GB usable >= ${MIN_DISK_GB} GB" \
    || die "Need ${MIN_DISK_GB} GB free at ${disk_target}, found ${disk} (plus ${reclaim:-0} MB reclaimable from other models). Free space, use --models-dir on a bigger filesystem, or pick a smaller --catalog."
}

preflight() {
  log "Pre-flight checks"
  detect_docker
  machine_report

  require_port "$API_PORT"
  # The UI port is published by the login proxy when COLI_MODE=web, and by
  # nothing at all in --serve-only. Checked unconditionally so a collision is
  # reported here rather than as a compose error halfway through.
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
      dk run --rm -v "$(dirname "$VENDOR_DIR"):/out" debian:stable-slim \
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
readonly MIN_MODEL_MB=1000

# Size each catalog entry actually occupies, from c/setup_catalog.py's disk_gb
# (GB, i.e. 10^9 bytes). Used only to answer "did the download finish?", which
# the marker files cannot: an interrupted GGUF leaves its marker and a partial
# file, and 1.5 GB of a 2.56 GB model would otherwise look installed.
#
# 85% of the expected size is the threshold - generous enough for filesystem
# overhead and du's MiB rounding, strict enough to reject a half download.
# Unknown ids fall back to MIN_MODEL_MB, i.e. the old behaviour.
required_model_mb() {
  local gb=""
  case "$CATALOG_ID" in
    bonsai-9b)      gb=2.56 ;;
    bonsai-27b)     gb=7.91 ;;
    bonsai-4b)      gb=1.21 ;;
    inkling2-mini)  gb=18.3 ;;
    qwen38-27b-iq2) gb=9    ;;
    qwen3-coder-q3) gb=13.8 ;;
  esac
  if [[ -n "$gb" ]]; then
    awk -v g="$gb" 'BEGIN { printf "%d", g * 850 }'
  else
    printf '%s' "$MIN_MODEL_MB"
  fi
}

# `coli setup` puts the snapshot at <--dir>/<catalog-id>, so the name is not a
# mystery. Check that exact directory first: scanning is only a fallback, and it
# used to be the primary - which meant that with two models on disk it could
# hand the container the OLD one (whichever `ls` returned first) and then serve
# a model the user thought they had replaced.
detect_model_subdir() {
  local d mb need
  need=$(required_model_mb)
  local want="$MODELS_DIR/$CATALOG_ID"
  if [[ -d "$want" ]]; then
    if [[ -f "$want/config.json" || -d "$want/.colibri" || -f "$want/model_index.json" || -f "$want/gguf.json" ]]; then
      mb=$(du -sm -- "$want" 2>/dev/null | awk '{print $1}')
      if [[ -n "${mb:-}" && "$mb" -ge "$need" ]]; then
        printf '%s\n' "$CATALOG_ID"
        return 0
      fi
      warn "ignoring incomplete snapshot ${CATALOG_ID} (${mb:-?} MB < ${need} MB expected)"
    fi
  fi

  for d in "$MODELS_DIR"/*/; do
    [[ -d "$d" ]] || continue
    [[ -f "$d/config.json" || -d "$d/.colibri" || -f "$d/model_index.json" || -f "$d/gguf.json" ]] || continue
    mb=$(du -sm -- "$d" 2>/dev/null | awk '{print $1}')
    if [[ -n "${mb:-}" && "$mb" -ge "$need" ]]; then
      basename -- "$d"; return 0
    fi
    warn "ignoring incomplete snapshot $(basename -- "$d") (${mb:-?} MB < ${need} MB expected)"
  done
  return 1
}

# Is this directory one that prune_old_models() may delete?
#
# One predicate, used by both the pruner and the disk estimate, so "what the
# check counts as reclaimable" and "what the pruner actually removes" cannot
# drift apart - a mismatch there is a check that passes and a download that then
# fails for space.
prunable_snapshot() {
  local d="$1" root_real="$2" real
  real="$(realpath -m -- "$d")"
  case "$real" in
    "$root_real"*) : ;;
    *) return 1 ;;                       # resolves outside MODELS_DIR
  esac
  # Never anything INSIDE the model being kept - a nested marker file would
  # otherwise be "a snapshot that is not the target" and take the model with it.
  [[ "$real" == "$root_real$CATALOG_ID" || "$real" == "$root_real$CATALOG_ID/"* ]] && return 1
  [[ -n "${MODEL_SUBDIR:-}" ]] \
    && [[ "$real" == "$root_real$MODEL_SUBDIR" || "$real" == "$root_real$MODEL_SUBDIR/"* ]] \
    && return 1
  [[ -f "$d/config.json" || -d "$d/.colibri" || -f "$d/model_index.json" || -f "$d/gguf.json" ]] || return 1
  return 0
}

# Space the prune will free, in MB.
#
# The disk check has to count it: a box holding an 8 GB model that is about to
# be replaced has plenty of room for a 2.6 GB one, and measuring free space
# alone would reject that install.
reclaimable_mb() {
  if [[ "$DO_KEEP_MODELS" -eq 1 || "$DO_DOWNLOAD" -eq 0 ]]; then
    printf '0'; return 0
  fi
  local root_real d mb total=0
  root_real="$(realpath -m -- "$MODELS_DIR")/"
  for d in "$MODELS_DIR"/*/; do
    [[ -d "$d" ]] || continue
    prunable_snapshot "${d%/}" "$root_real" || continue
    mb=$(du -sm -- "${d%/}" 2>/dev/null | awk '{print $1}')
    total=$((total + ${mb:-0}))
  done
  printf '%s' "$total"
}

# Delete snapshots of models that are not the one being installed.
#
# This exists because the box has ~17 GB: the new model does not fit beside the
# old one, and a leftover snapshot is also a way for the wrong model to be
# served (see detect_model_subdir). It deletes gigabytes, so it is deliberately
# narrow - see prunable_snapshot() for exactly what qualifies:
#
#   - only DIRECT children of MODELS_DIR, never a recursive sweep
#   - only directories carrying a colibri marker (config.json, .colibri,
#     model_index.json, gguf.json) - an unrelated folder in there is left alone
#   - realpath must stay inside MODELS_DIR, so a symlink cannot reach out of it
#   - the target directory and $MODEL_SUBDIR are never touched
#   - every path and its size are printed before anything is removed
#   - --keep-models skips all of it; --check never gets here
prune_old_models() {
  if [[ "$DO_KEEP_MODELS" -eq 1 ]]; then
    info "keeping other model snapshots (--keep-models)"
    return 0
  fi
  # --skip-download means "this directory is already exactly what I want". The
  # snapshot in it may not be named after --catalog (a hand-imported GGUF, for
  # one), and deleting on a name mismatch would destroy the very model the user
  # just told us to use.
  if [[ "$DO_DOWNLOAD" -eq 0 ]]; then
    info "keeping models (--skip-download: not pruning a directory you manage)"
    return 0
  fi

  log "Removing snapshots that are not ${CATALOG_ID}"
  local root_real d f real mb total=0 n=0
  root_real="$(realpath -m -- "$MODELS_DIR")/"

  # The engine keeps the shards open while it runs; deleting underneath a live
  # process works on Linux but leaves the container serving a file that no
  # longer has a name. Stop it first - it is about to be recreated anyway.
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'colibri-qwen3-coder'; then
    info "stopping the running container (it has the old shards open)"
    docker stop colibri-qwen3-coder >/dev/null 2>&1 || true
  fi

  # Collect first, delete second: the user sees the whole list before anything
  # disappears, and a path that fails the safety check cannot be half-removed.
  #
  # Depth 1 and 2, not just 1. `coli setup` writes <dir>/<catalog-id>, but an
  # earlier install, a hand-made import or a models root with one level of
  # grouping (models/hf/<id>) leaves the snapshot one level down - and that is
  # exactly the copy that "I deleted it" misses.
  local -a victims=()
  while IFS= read -r d; do
    prunable_snapshot "$d" "$root_real" && victims+=("$d")
  done < <(find "$MODELS_DIR" -mindepth 1 -maxdepth 2 -type d 2>/dev/null | sort)

  # Loose weights sitting directly in MODELS_DIR belong to no snapshot, so no
  # marker check can catch them. They are still the old model on disk.
  while IFS= read -r f; do
    [[ -n "$f" ]] && victims+=("$f")
  done < <(find "$MODELS_DIR" -maxdepth 1 -type f \
             \( -name '*.gguf' -o -name '*.safetensors' \) 2>/dev/null | sort)

  for d in ${victims[@]+"${victims[@]}"}; do
    real="$(realpath -m -- "$d")"
    mb=$(du -sm -- "$d" 2>/dev/null | awk '{print $1}')
    mb="${mb:-0}"
    if [[ -d "$d" ]]; then
      info "deleting $(basename -- "$d")/  (${mb} MB)  ${real}"
    else
      info "deleting $(basename -- "$d")  (${mb} MB, loose file)  ${real}"
    fi
    if rm -rf -- "$real"; then
      total=$((total + mb)); n=$((n + 1))
    else
      warn "could not delete ${real} - remove it by hand: sudo rm -rf ${real}"
    fi
  done

  # A symlink pointing at a model outside MODELS_DIR is skipped above by the
  # containment check. Say so, rather than leaving the user to wonder.
  while IFS= read -r d; do
    [[ -L "$d" ]] || continue
    real="$(realpath -m -- "$d")"
    case "$real" in
      "$root_real"*) : ;;
      *) warn "skipping ${d} -> ${real}: outside ${MODELS_DIR}, not ours to delete" ;;
    esac
  done < <(find "$MODELS_DIR" -mindepth 1 -maxdepth 2 -type l 2>/dev/null)

  if [[ "$n" -eq 0 ]]; then
    ok "nothing to remove"
  else
    ok "removed ${n} snapshot(s), ~${total} MB freed"
  fi
}

# Prove the model directory holds exactly one model.
#
# "the prune ran" and "the old model is gone" are different claims, and on a
# 17 GB disk the second one is the one that matters. Deletion stays predictable
# (direct children of MODELS_DIR, marker required), so anything that survived
# deeper down is REPORTED with the exact command to remove it - a recursive
# `rm -rf` keyed on a name pattern is how a dataset gets deleted by accident.
verify_single_model() {
  if [[ "$DO_KEEP_MODELS" -eq 1 || "$DO_DOWNLOAD" -eq 0 ]]; then
    return 0
  fi

  log "Verifying the model directory"
  local keep="${MODEL_SUBDIR:-$CATALOG_ID}"
  local f n=0

  if [[ ! -d "$MODELS_DIR/$keep" ]]; then
    warn "${MODELS_DIR}/${keep} is missing - nothing to verify"
    return 0
  fi

  # Weights anywhere under MODELS_DIR but not under the model in use. depth 3
  # reaches models/<a>/<b>/ and stops; deeper than that is not a colibri layout.
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    warn "leftover outside ${keep}/: ${f}"
    n=$((n + 1))
  done < <(find "$MODELS_DIR" -mindepth 1 -maxdepth 3 \
             \( -name '*.gguf' -o -name '*.safetensors' -o -name 'model_index.json' \) \
             -not -path "${MODELS_DIR}/${keep}/*" -print 2>/dev/null | head -20)

  if [[ "$n" -gt 0 ]]; then
    warn "${n} file(s) outside ${keep}/ still carry model weights."
    warn "Remove the directory they sit in, by hand:"
    warn "  sudo rm -rf <the directory printed above>"
    warn "The installer will not sweep these up: a recursive delete keyed on a"
    warn "name pattern is how the wrong directory gets removed."
  else
    ok "no model weights anywhere under ${MODELS_DIR} except ${keep}/"
  fi

  info "${MODELS_DIR} contains:"
  local d
  for d in "$MODELS_DIR"/*; do
    [[ -e "$d" ]] || continue
    printf '        %s\n' "$(basename -- "$d")"
  done

  # Two places a second copy can hide OUTSIDE the models directory. Reported,
  # never deleted: they are not ours to remove, and a wrong guess there costs
  # more than the disk space it saves.
  local elsewhere=0 p
  for p in "${HOME:-/root}/colibri-models" "${HOME:-/root}/.cache/huggingface/hub"; do
    [[ -d "$p" ]] || continue
    [[ "$(realpath -m -- "$p")" == "$(realpath -m -- "$MODELS_DIR")" ]] && continue
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      warn "another copy outside ${MODELS_DIR}: ${f}"
      elsewhere=$((elsewhere + 1))
    # Depth 1 is enough: colibri's own root holds <catalog-id>/ directly, and an
    # HF cache holds models--<org>--<name>/. Going deeper only lists the files
    # inside those directories, which is noise on top of the directory itself.
    done < <(find "$p" -maxdepth 1 \
               \( -iname '*bonsai*' -o -name '*.gguf' -o -name '*.safetensors' \) \
               -print 2>/dev/null | head -10)
  done
  if [[ "$elsewhere" -gt 0 ]]; then
    warn "These are outside ${MODELS_DIR}, so this script will not delete them."
    warn "If you do not want them:  sudo rm -rf <path printed above>"
  fi
}

# Clear the engine's state directory when the model changes.#
# state/ holds setup.json (which model was chosen), install-state.json (resume
# markers) and the tuner profile. Carried across a switch, setup.json alone
# makes `coli setup` believe the job is already done, and a tuner profile
# measured on a 27B is simply wrong for a 9B. The directory itself is kept -
# it is a bind mount that must stay owned by the container's uid 1000.
reset_state() {
  [[ -d "$STATE_DIR" ]] || return 0

  local prev="" n
  if [[ -f "$ENV_FILE" ]]; then
    prev=$(sed -n "s/^MODEL_SUBDIR='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" "$ENV_FILE" | head -n1)
  fi
  if [[ -n "$prev" && "$prev" == "$CATALOG_ID" ]]; then
    info "state kept: ${CATALOG_ID} was already the configured model"
    return 0
  fi

  n=$(find "$STATE_DIR" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
  [[ "$n" -eq 0 ]] && return 0

  log "Resetting engine state for the new model"
  info "${STATE_DIR} holds ${n} entry/entries from ${prev:-an earlier install}"
  find "$STATE_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
  ok "setup.json, install-state.json and the old tuner profile are gone"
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
    dk run --rm "${tty[@]}" \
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

# ------------------------------------------------------------------ UI login
# The chat UI ships with no authentication. That is fine on a laptop and wrong
# here: the UI proxies /v1 with the gateway key injected server-side, so whoever
# opens the page gets the model, and the model is this CPU. A bot sweeping the
# tunnel hostname costs nothing to run and everything to serve.
#
# So the UI is no longer published directly. A Caddy sidecar sits on the host
# port, demands a password, and only then proxies to 8790. Same defaults as the
# API key: generate one, keep it in .env, reuse it on re-run so a re-install
# never silently locks the user out of their own UI.
resolve_ui_auth() {
  if [[ "$COLI_MODE" != "web" ]]; then
    UI_AUTH_MODE="off"
    return 0
  fi

  log "Chat UI login"
  case "$UI_AUTH_MODE" in
    off)
      UI_PASSWORD=""
      warn "the chat UI will be OPEN - anyone who can reach port ${UI_PORT} gets this CPU"
      ;;
    set)
      [[ -n "$UI_PASSWORD" ]] || die "--ui-password was given but empty; use --no-ui-auth to leave the UI open"
      ;;
    auto)
      if [[ -f "$ENV_FILE" ]]; then
        UI_PASSWORD=$(sed -n "s/^UI_PASSWORD='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" "$ENV_FILE" | head -n1)
      fi
      if [[ -n "${UI_PASSWORD:-}" ]]; then
        info "reusing the existing login from .env"
      else
        UI_PASSWORD=$(gen_key | cut -c1-24)
        info "generated a login (pass --no-ui-auth to disable, --ui-password to choose your own)"
      fi
      ;;
    *)
      die "internal: bad UI_AUTH_MODE '${UI_AUTH_MODE}'"
      ;;
  esac

  [[ -z "$UI_PASSWORD" ]] && return 0

  # The password is written to .env, which cannot encode a quote or a newline.
  # It is handed to `caddy hash-password` as a single argv item, so spaces, '#'
  # and '$' are all safe; only those two characters are not.
  case "$UI_PASSWORD" in
    *\'*)    die "UI password may not contain a single quote" ;;
    *$'\n'*) die "UI password may not contain a newline" ;;
  esac
  [[ "$UI_USER" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "UI username may only use A-Z a-z 0-9 . _ - (got '${UI_USER}')"
}

# Render caddy/Caddyfile from caddy/Caddyfile.in.
#
# The bcrypt hash is written into the file rather than passed through .env:
# compose interpolates '$', and every bcrypt hash starts '$2a$'. A hash that
# lost a character there would lock the user out with a config that looks fine.
render_caddyfile() {
  [[ "$COLI_MODE" == "web" ]] || return 0

  local template="$CADDY_DIR/Caddyfile.in"
  [[ -f "$template" ]] || die "missing ${template} - re-clone the repo"

  local block
  if [[ -z "$UI_PASSWORD" ]]; then
    block=$'\t# UI login is OFF (--no-ui-auth): this port proxies straight to the\n\t# chat UI. Anyone who can reach it can use this machine.'
  else
    local hash
    hash=$(dk run --rm --entrypoint caddy caddy:2-alpine \
             hash-password --plaintext "$UI_PASSWORD" 2>/dev/null) \
      || die "could not hash the UI password (docker run caddy:2-alpine failed)"
    hash=$(printf '%s' "$hash" | tr -d '\r\n')
    # A bcrypt hash from caddy always starts '$2'. Anything else means the
    # command failed in a way that still exited 0, and Caddy would reject it.
    [[ "$hash" == \$2* ]] || die "unexpected output from 'caddy hash-password': ${hash}"
    block=$(printf '\t# The login. bcrypt, cost 14 (caddy default).\n\tbasic_auth {\n\t\t%s %s\n\t}' \
              "$UI_USER" "$hash")
  fi

  # awk, not sed: the hash contains '/' and '$', both of which sed would treat
  # as syntax. ENVIRON carries the block without shell re-expansion.
  local new="$CADDY_DIR/Caddyfile.new"
  UI_AUTH_BLOCK="$block" awk '
    $0 == "@UI_AUTH_BLOCK@" { print ENVIRON["UI_AUTH_BLOCK"]; next }
    { print }
  ' "$template" > "$new" \
    || die "could not render ${CADDY_DIR}/Caddyfile"

  # Format, then validate, on the candidate - not on the live file, so a bad
  # render cannot break a working deployment. `caddy fmt` is not cosmetic: it
  # normalises the indentation the awk step produced, and Caddy warns on every
  # start otherwise. Validate is what makes a typo fail now instead of as a
  # container that restarts forever with the port published and nothing behind
  # it - which looks exactly like "the UI is broken".
  local out
  if ! out=$(dk run --rm -v "$(to_host_path "$CADDY_DIR"):/etc/caddy" caddy:2-alpine \
        sh -c 'caddy fmt --overwrite /etc/caddy/Caddyfile.new >/dev/null 2>&1 || exit 1
               caddy validate --config /etc/caddy/Caddyfile.new --adapter caddyfile' 2>&1); then
    printf '%s\n' "$out" >&2
    rm -f "$new"
    die "refusing to install a UI proxy config Caddy rejects"
  fi

  # Install it, then make the running proxy read it.
  #
  # There is no "did it actually change?" shortcut worth having: bcrypt salts
  # every hash, so rendering the same password twice produces a different line
  # and the file always differs. The restart is unconditional for that reason -
  # and it has to happen, because Caddy reads its configuration ONCE at start
  # (`admin off`, so nothing reloads it) and compose does not recreate a
  # container because a bind-mounted file changed. Without this, a new password
  # would sit in caddy/Caddyfile while the proxy kept the old hash: the
  # installer prints the new one, .env holds it, and the login rejects it.
  mv "$new" "$CADDY_DIR/Caddyfile"
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'colibri-ui-auth'; then
    info "restarting the login proxy so it loads the new config"
    docker restart colibri-ui-auth >/dev/null 2>&1 \
      || warn "could not restart colibri-ui-auth - run: docker restart colibri-ui-auth"
  fi

  if [[ -n "$UI_PASSWORD" ]]; then
    ok "login required: user '${UI_USER}' (password in .env)"
  else
    warn "no login - the UI is reachable by anyone who finds the port"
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
    printf 'UI_USER=%s\n'        "$(env_quote "$UI_USER")"
    printf 'UI_PASSWORD=%s\n'    "$(env_quote "$UI_PASSWORD")"
    printf 'COLI_ARCH=%s\n'      "$(env_quote "$ARCH")"
  } >"$tmp"
  chmod 600 "$tmp"          # holds the API key and the UI password
  mv "$tmp" "$ENV_FILE"
  ok "configuration written"
}

# ---------------------------------------------------------------------- runtime
compose_up() {
  log "Starting containers"
  dc up -d --no-build

  # `up -d` recreates a container whose image changed, but it decides that from
  # the compose file and the image tag. If the tag was rebuilt underneath a
  # running container and compose did not notice, the old container keeps
  # serving the old code - so compare the image IDs and force it if they differ.
  local running image_id
  running=$(docker inspect -f '{{.Image}}' colibri-qwen3-coder 2>/dev/null || true)
  image_id=$(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null || true)
  if [[ -n "$running" && -n "$image_id" && "$running" != "$image_id" ]]; then
    info "running container predates the current image - recreating"
    dc up -d --no-build --force-recreate
  fi

  ok "containers started"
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
  #
  # Order matters: the authenticated probe first, because it is the one that
  # retries while the login proxy and the UI come up. Only once something
  # answers do we ask the second question - does it answer without credentials?
  if [[ "$COLI_MODE" == "web" ]]; then
    local viaui="" rc=1 i authui=()
    [[ -n "$UI_PASSWORD" ]] && authui=(-u "${UI_USER}:${UI_PASSWORD}")
    for i in $(seq 1 10); do
      viaui=$(curl -fsS --max-time 5 ${authui[@]+"${authui[@]}"} \
                "http://127.0.0.1:${UI_PORT}/v1/models" 2>&1) \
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
      # Distinguish "nothing is listening" from "the login rejected me". They
      # look identical to curl -f, and they are completely different bugs: the
      # second one means the password in .env and the hash Caddy loaded disagree,
      # which happens when the proxy was not restarted after the config changed.
      local code
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
               ${authui[@]+"${authui[@]}"} "http://127.0.0.1:${UI_PORT}/v1/models" \
               2>/dev/null || echo 000)
      case "$code" in
        401) warn "the login proxy rejected '${UI_USER}' with the password from .env."
             warn "The proxy is running a hash that does not match. Fix:"
             warn "  docker restart colibri-ui-auth"
             warn "then re-run this check. If it still fails, rotate:"
             warn "  ./install.sh --ui-password 'new-secret'" ;;
        000) warn "no chat UI answering on :${UI_PORT} (COLI_MODE=${COLI_MODE})"
             info "$(printf '%s' "$viaui" | head -c 200)" ;;
        *)   warn "the chat UI answered HTTP ${code} (expected 200 with a model):"
             info "$(printf '%s' "$viaui" | head -c 200)" ;;
      esac
    fi

    # 2b: the door must be SHUT. A UI that answers 200 to an anonymous request
    # means the login proxy is missing, misconfigured, or bypassed - and that is
    # the one failure this whole arrangement exists to prevent.
    if [[ -n "$UI_PASSWORD" ]]; then
      local anon
      anon=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
               "http://127.0.0.1:${UI_PORT}/v1/models" 2>/dev/null || echo 000)
      case "$anon" in
        401) ok "the chat UI refuses an anonymous request (401)" ;;
        000) warn "nothing answering on :${UI_PORT} - the login proxy may not have started"
             warn "Check: docker compose --profile ui ps" ;;
        *)   warn "the chat UI answered HTTP ${anon} with NO credentials."
             warn "The login is not in front of it. Check: docker compose --profile ui ps" ;;
      esac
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
  if [[ "$COLI_MODE" == "web" && -n "$UI_PASSWORD" ]]; then
    printf '  UI login      %s  /  %s\n' "$UI_USER" "$UI_PASSWORD"
  fi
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
  if [[ "$COLI_MODE" == "web" && -z "$UI_PASSWORD" ]]; then
    printf '\n%s\n' "${C_YEL}${C_BOLD}Security${C_RESET}"
    printf '  The chat UI has NO login. Anyone who can reach port %s - a bot\n' "$UI_PORT"
    printf '  sweeping the tunnel hostname included - can chat, which means they\n'
    printf '  can use this CPU. To close it:  ./install.sh   (a login is\n'
    printf '  generated by default), or ./install.sh --ui-password <secret>\n'
  fi
  printf '\n'
}

do_down() {
  log "Stopping"
  dc down 2>/dev/null || $DC down 2>/dev/null || true
  ok "containers removed (model in ${MODELS_DIR} and the image are kept)"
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
  # Before the download, not after: detect_model_subdir() looks for
  # <models-dir>/<catalog-id>, and leaving the old snapshot in place only
  # invites it to be picked up as "already downloaded". The new model is 2.6 GB
  # and preflight has already confirmed 8 GB free, so removing first is safe.
  prune_old_models
  reset_state
  download_model
  resolve_auth
  resolve_ui_auth
  render_caddyfile
  write_env
  compose_up
  wait_healthy
  smoke_test
  verify_single_model
  print_summary
}

# Run only when executed, not when sourced. Sourcing defines the functions and
# changes nothing - which is how the renderer for caddy/Caddyfile gets tested
# without deploying anything.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
