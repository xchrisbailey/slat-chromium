#!/usr/bin/env bash
set -euo pipefail

# Resets $SRC_DIR to clean slat-cef-base (and $CEF_DIR to $CEF_COMMIT)
# and applies ordered patch series from patches/.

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
[[ -d "$CEF_DIR/.git" ]] || die "CEF checkout not found at $CEF_DIR; run ./scripts/01-fetch.sh first"
git -C "$SRC_DIR" rev-parse --verify slat-cef-base >/dev/null 2>&1 || die "Missing slat-cef-base tag in $SRC_DIR"

if [[ "$CHECK_ONLY" -eq 0 ]]; then
  log "Resetting $SRC_DIR to slat-cef-base and $CEF_DIR to $CEF_COMMIT..."
  git -C "$SRC_DIR" reset --hard slat-cef-base
  git -C "$SRC_DIR" clean -fd -e out -e cef
  git -C "$CEF_DIR" reset --hard "$CEF_COMMIT"
fi

LAYERS=(
  "00-ungoogled"
  "10-helium-privacy"
  "20-slat-osr"
  "30-slat-features"
)

APPLIED=0
apply_series_for_repo() {
  local repo_dir="$1"
  local layer="$2"
  local series_file="$3"
  local prefix="$4"
  [[ -f "$series_file" ]] || return 0
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [[ -n "$line" ]] || continue
    patch_path="$PATCHES_DIR/$layer/$line"
    [[ -f "$patch_path" ]] || die "Missing patch referenced in $series_file: $patch_path"
    log "Checking ${prefix}patch: $layer/$line"
    git -C "$repo_dir" apply --check "$patch_path"
    if [[ "$CHECK_ONLY" -eq 0 ]]; then
      log "Applying ${prefix}patch: $layer/$line"
      git -C "$repo_dir" apply "$patch_path"
    fi
    APPLIED=$((APPLIED + 1))
  done <"$series_file"
}

for layer in "${LAYERS[@]}"; do
  apply_series_for_repo "$SRC_DIR" "$layer" "$PATCHES_DIR/$layer/series" ""
  apply_series_for_repo "$CEF_DIR" "$layer" "$PATCHES_DIR/$layer/cef-series" "CEF "
done

log "Patch pass complete ($APPLIED patches processed; check_only=$CHECK_ONLY)."
