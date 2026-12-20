#!/usr/bin/env bash
set -euo pipefail

# Resets $SRC_DIR to clean slat-cef-base and applies ordered patch series from patches/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

CHECK_ONLY=0
if [[ "${1:-}" == "--check" ]]; then
  CHECK_ONLY=1
elif [[ -n "${1:-}" ]]; then
  die "Unknown option: $1 (supported: --check)"
fi

load_versions
[[ -d "$SRC_DIR/.git" ]] || die "Chromium checkout not found at $SRC_DIR; run ./scripts/01-fetch.sh first"
git -C "$SRC_DIR" rev-parse --verify slat-cef-base >/dev/null 2>&1 || die "Missing slat-cef-base tag in $SRC_DIR"

if [[ "$CHECK_ONLY" -eq 0 ]]; then
  log "Resetting $SRC_DIR to slat-cef-base..."
  git -C "$SRC_DIR" reset --hard slat-cef-base
  git -C "$SRC_DIR" clean -fd -e out -e cef
fi

LAYERS=(
  "00-ungoogled"
  "10-helium-privacy"
  "20-slat-osr"
  "30-slat-features"
)

APPLIED=0
for layer in "${LAYERS[@]}"; do
  series_file="$PATCHES_DIR/$layer/series"
  [[ -f "$series_file" ]] || continue
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [[ -n "$line" ]] || continue
    patch_path="$PATCHES_DIR/$layer/$line"
    [[ -f "$patch_path" ]] || die "Missing patch referenced in $series_file: $patch_path"
    log "Checking patch: $layer/$line"
    git -C "$SRC_DIR" apply --check "$patch_path"
    if [[ "$CHECK_ONLY" -eq 0 ]]; then
      log "Applying patch: $layer/$line"
      git -C "$SRC_DIR" apply "$patch_path"
    fi
    APPLIED=$((APPLIED + 1))
  done <"$series_file"
done

log "Patch pass complete ($APPLIED patches processed; check_only=$CHECK_ONLY)."
