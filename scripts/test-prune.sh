#!/usr/bin/env bash
# Local harness for prune_old_models + reset_state. Builds a throwaway tree,
# never touches the real models directory, and needs no model download.
set -Eeuo pipefail
cd "$(dirname "$0")/.."

# shellcheck disable=SC1091
source ./install.sh

SANDBOX="/tmp/prunetest.$$"
rm -rf "$SANDBOX" 2>/dev/null || true
mkdir -p "$SANDBOX"
trap 'rm -rf "$SANDBOX" 2>/dev/null || true' EXIT

mkdir -p "$SANDBOX/models/bonsai-27b" "$SANDBOX/models/bonsai-9b" \
         "$SANDBOX/models/not-a-model" "$SANDBOX/outside/bonsai-27b" \
         "$SANDBOX/models/hf/bonsai-27b" "$SANDBOX/models/bonsai-9b/nested" \
         "$SANDBOX/state/logs"

# Real snapshots carry a marker and a shard.
head -c 2000000 /dev/zero > "$SANDBOX/models/bonsai-27b/Ternary-Bonsai-2.5-27B-Q2_0-mtp.gguf"
printf '{"repo":"prism-ml/Ternary-Bonsai-2.5-27B-GGUF"}\n' > "$SANDBOX/models/bonsai-27b/gguf.json"
printf '{"model_type":"qwen3"}\n' > "$SANDBOX/models/bonsai-27b/config.json"

head -c 500000 /dev/zero > "$SANDBOX/models/bonsai-9b/Ternary-Bonsai-2-9B-Q2_0.gguf"
printf '{"model_type":"qwen3"}\n' > "$SANDBOX/models/bonsai-9b/config.json"

# A second copy one level down (models/hf/<id>), the shape a hand-made import or
# an older layout leaves behind. Must go too - this is the copy that "I deleted
# it" misses.
head -c 300000 /dev/zero > "$SANDBOX/models/hf/bonsai-27b/Ternary-Bonsai-2.5-27B-Q2_0-mtp.gguf"
printf '{"model_type":"qwen3"}\n' > "$SANDBOX/models/hf/bonsai-27b/config.json"

# A marker file INSIDE the model being kept. It must survive: "a snapshot that
# is not the target" must never match a path under the target.
printf '{"model_type":"qwen3"}\n' > "$SANDBOX/models/bonsai-9b/nested/config.json"

# Loose weights directly in models/, belonging to no snapshot.
head -c 100000 /dev/zero > "$SANDBOX/models/stray-27b.gguf"

# Not a snapshot: no marker. Must survive.
echo "holiday photos" > "$SANDBOX/models/not-a-model/IMG_0001.jpg"

# A symlink to a snapshot OUTSIDE models/. Must be skipped, and the target must
# survive - this is the case that a plain `rm -rf` on the glob would get wrong.
printf '{"model_type":"qwen3"}\n' > "$SANDBOX/outside/bonsai-27b/config.json"
head -c 1000 /dev/zero > "$SANDBOX/outside/bonsai-27b/shard.bin"
HAVE_SYMLINK=0
if ln -s "$SANDBOX/outside/bonsai-27b" "$SANDBOX/models/escape" 2>/dev/null; then
  HAVE_SYMLINK=1
else
  echo "note: cannot create symlinks here, skipping the escape test"
fi

printf '{"model":"bonsai-27b"}\n' > "$SANDBOX/state/setup.json"
printf '{"status":"done"}\n'      > "$SANDBOX/state/install-state.json"
echo "old log" > "$SANDBOX/state/logs/setup.log"

MODELS_DIR="$SANDBOX/models"
STATE_DIR="$SANDBOX/state"
CATALOG_ID="bonsai-9b"
MODEL_SUBDIR=""
ENV_FILE="$SANDBOX/nonexistent.env"
DO_KEEP_MODELS=0

echo "=== before ==="
find "$SANDBOX" -maxdepth 3 -mindepth 1 | sed "s|$SANDBOX|.|" | sort

echo
echo "=== prune_old_models ==="
prune_old_models

echo
echo "=== reset_state ==="
reset_state

echo
echo "=== after ==="
find "$SANDBOX" -maxdepth 3 -mindepth 1 | sed "s|$SANDBOX|.|" | sort

echo
echo "=== assertions ==="
fail=0
[[ -d "$SANDBOX/models/bonsai-9b" ]]        || { echo "FAIL: target was deleted"; fail=1; }
[[ ! -e "$SANDBOX/models/bonsai-27b" ]]     || { echo "FAIL: old model survived"; fail=1; }
[[ ! -e "$SANDBOX/models/hf/bonsai-27b" ]]  || { echo "FAIL: the nested copy survived"; fail=1; }
[[ ! -e "$SANDBOX/models/stray-27b.gguf" ]] || { echo "FAIL: the loose weight file survived"; fail=1; }
[[ -f "$SANDBOX/models/bonsai-9b/nested/config.json" ]] \
  || { echo "FAIL: deleted a marker file INSIDE the kept model"; fail=1; }
[[ -d "$SANDBOX/models/not-a-model" ]]      || { echo "FAIL: unrelated dir was deleted"; fail=1; }
[[ -d "$SANDBOX/outside/bonsai-27b" ]]      || { echo "FAIL: symlink target was deleted"; fail=1; }
if [[ "$HAVE_SYMLINK" -eq 1 ]]; then
  [[ -L "$SANDBOX/models/escape" ]] || { echo "FAIL: the symlink itself was removed"; fail=1; }
fi
[[ -d "$SANDBOX/state" ]]                   || { echo "FAIL: state dir itself was removed"; fail=1; }
[[ -z "$(find "$SANDBOX/state" -mindepth 1 -maxdepth 1)" ]] || { echo "FAIL: state contents survived"; fail=1; }
[[ "$fail" -eq 0 ]] && echo "all assertions passed"
