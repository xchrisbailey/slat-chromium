#!/usr/bin/env bash
set -euo pipefail

# Configures GN args and builds arm64 CEF framework via cef_create_projects + autoninja.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

load_versions
check_macos_prereqs
ensure_depot_tools_in_path

if [[ ! -f "$DEPOT_TOOLS_DIR/python3_bin_reldir.txt" ]] && [[ -x "$DEPOT_TOOLS_DIR/ensure_bootstrap" ]]; then
  log "Bootstrapping depot_tools..."
  "$DEPOT_TOOLS_DIR/ensure_bootstrap"
fi

[[ -d "$CEF_DIR" ]] || die "CEF checkout not found at $CEF_DIR; run ./scripts/01-fetch.sh first"
[[ -f "$GN_ARGS_FILE" ]] || die "GN args file missing: $GN_ARGS_FILE"

GN_ITEMS=()
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  line="${raw_line%%#*}"
  line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -n "$line" ]] || continue
  # Convert `key = value` -> `key=value` for CEF's shlex-based GN_DEFINES parser.
  compact="$(printf '%s' "$line" | sed -E 's/[[:space:]]*=[[:space:]]*/=/')"
  GN_ITEMS+=("$compact")
done <"$GN_ARGS_FILE"

if command -v sccache >/dev/null 2>&1; then
  GN_ITEMS+=("cc_wrapper=\"$(command -v sccache)\"")
fi

GN_DEFINES="${GN_ITEMS[*]}"
export GN_DEFINES
export CEF_ENABLE_ARM64=1
export GN_OUT_CONFIGS="Release_GN_arm64"

log "Generating CEF/Chromium GN project files with GN_DEFINES: $GN_DEFINES"
(
  cd "$CEF_DIR"
  python3 tools/gclient_hook.py
)

# Discover the macOS CEF framework Ninja target cleanly.
TARGET="${SLAT_CEF_NINJA_TARGET:-cefsimple}"
if [[ -f "$CEF_DIR/BUILD.gn" ]] && grep -q 'mac_framework_bundle("cef_framework")' "$CEF_DIR/BUILD.gn"; then
  TARGET="cef_framework"
fi

log "Building target '$TARGET' in $OUT_DIR..."
autoninja -C "$OUT_DIR" "$TARGET"

FRAMEWORK_PATH="$OUT_DIR/Chromium Embedded Framework.framework"
if [[ ! -d "$FRAMEWORK_PATH" ]]; then
  FRAMEWORK_PATH="$(find "$OUT_DIR" -maxdepth 4 -type d -name "Chromium Embedded Framework.framework" | head -n 1 || true)"
fi
[[ -d "${FRAMEWORK_PATH:-}" ]] || die "Built Chromium Embedded Framework.framework not found under $OUT_DIR"
log "Built framework at: $FRAMEWORK_PATH"
