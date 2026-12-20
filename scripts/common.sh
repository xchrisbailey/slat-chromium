#!/usr/bin/env bash
# Shared environment, versions.toml parser, and prerequisite helpers for slat-chromium.

if [[ -z "${SLAT_CHROMIUM_ROOT:-}" ]]; then
  SLAT_CHROMIUM_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
export SLAT_CHROMIUM_ROOT

VERSIONS_FILE="$SLAT_CHROMIUM_ROOT/versions.toml"
GN_ARGS_FILE="$SLAT_CHROMIUM_ROOT/gn/args.macos-arm64.gn"
PATCHES_DIR="$SLAT_CHROMIUM_ROOT/patches"
DIST_DIR="$SLAT_CHROMIUM_ROOT/dist"

BUILD_DIR="${SLAT_CHROMIUM_BUILD_DIR:-$HOME/Library/Caches/slat-chromium}"
DEPOT_TOOLS_DIR="$BUILD_DIR/depot_tools"
CHROMIUM_DIR="$BUILD_DIR/chromium"
SRC_DIR="$CHROMIUM_DIR/src"
CEF_DIR="$SRC_DIR/cef"
OUT_REL="out/Release_GN_arm64"
OUT_DIR="$SRC_DIR/$OUT_REL"

export VERSIONS_FILE GN_ARGS_FILE PATCHES_DIR DIST_DIR BUILD_DIR DEPOT_TOOLS_DIR CHROMIUM_DIR SRC_DIR CEF_DIR OUT_REL OUT_DIR

log() {
  printf '[slat-chromium] %s\n' "$*"
}

die() {
  printf '[slat-chromium] ERROR: %s\n' "$*" >&2
  exit 1
}

read_version_key() {
  local key="$1"
  python3 - "$VERSIONS_FILE" "$key" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    data = tomllib.load(f)
val = data.get(sys.argv[2])
if val is None:
    sys.exit(1)
print(val)
PY
}

load_versions() {
  [[ -f "$VERSIONS_FILE" ]] || die "Missing $VERSIONS_FILE"
  CHROMIUM_VERSION="$(read_version_key chromium_version)"
  CHROMIUM_BRANCH="$(read_version_key chromium_branch)"
  CHROMIUM_REVISION="$(read_version_key chromium_revision)"
  CEF_VERSION="$(read_version_key cef_version)"
  CEF_BRANCH="$(read_version_key cef_branch)"
  CEF_COMMIT="$(read_version_key cef_commit)"
  DEPOT_TOOLS_COMMIT="$(read_version_key depot_tools_commit)"
  SLAT_RELEASE="$(read_version_key slat_release)"
  TARGET_ARCH="$(read_version_key target_arch)"
  TARBALL_NAME="slat-cef-${CEF_VERSION}-${SLAT_RELEASE}-macos-${TARGET_ARCH}.tar.zst"
  export CHROMIUM_VERSION CHROMIUM_BRANCH CHROMIUM_REVISION CEF_VERSION CEF_BRANCH CEF_COMMIT DEPOT_TOOLS_COMMIT SLAT_RELEASE TARGET_ARCH TARBALL_NAME
}

require_cmd() {
  local cmd="$1"
  command -v "$cmd" >/dev/null 2>&1 || die "Required tool not found in PATH: $cmd"
}

check_macos_prereqs() {
  [[ "$(uname -s)" == "Darwin" ]] || die "slat-chromium scripts require macOS"
  [[ "$(uname -m)" == "arm64" ]] || die "slat-chromium expects Apple Silicon (arm64)"
  require_cmd git
  require_cmd python3
  require_cmd ninja
  require_cmd zstd
  require_cmd shasum
  require_cmd xcodebuild
  require_cmd xcrun
  xcrun --show-sdk-version >/dev/null 2>&1 || die "Xcode SDK not configured (run xcode-select --install)"
}

available_disk_gb() {
  local target="$1"
  while [[ ! -d "$target" ]]; do
    target="$(dirname "$target")"
  done
  df -Pk "$target" | awk 'NR==2 {printf "%d\n", int($4 / 1024 / 1024)}'
}

ensure_depot_tools_in_path() {
  if [[ -d "$DEPOT_TOOLS_DIR" ]]; then
    export PATH="$DEPOT_TOOLS_DIR:$PATH"
  fi
  export DEPOT_TOOLS_UPDATE=0
}
