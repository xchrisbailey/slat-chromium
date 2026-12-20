#!/usr/bin/env bash
set -euo pipefail

# Fetches depot_tools, shallow Chromium 158, and pinned CEF 158.0.7 into $SLAT_CHROMIUM_BUILD_DIR.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
elif [[ -n "${1:-}" ]]; then
  die "Unknown option: $1 (supported: --dry-run)"
fi

load_versions
check_macos_prereqs

FREE_GB="$(available_disk_gb "$BUILD_DIR")"
MIN_GB=150

log "Build dir:        $BUILD_DIR (${FREE_GB} GB free)"
log "Chromium version: $CHROMIUM_VERSION (branch $CHROMIUM_BRANCH, rev $CHROMIUM_REVISION)"
log "CEF version:      $CEF_VERSION (commit $CEF_COMMIT)"
log "depot_tools:      $DEPOT_TOOLS_COMMIT"
log "Release tag:      $SLAT_RELEASE"
if command -v sccache >/dev/null 2>&1; then
  log "Compiler cache:   sccache ($(command -v sccache))"
else
  log "Compiler cache:   none (install sccache for fast rebuilds)"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  if (( FREE_GB < MIN_GB )); then
    die "Insufficient disk space in $BUILD_DIR: ${FREE_GB} GB free, require >= ${MIN_GB} GB"
  fi
  log "Dry run checks passed."
  exit 0
fi

if (( FREE_GB < MIN_GB )) && [[ ! -d "$SRC_DIR/.git" ]]; then
  die "Insufficient disk space for initial fetch: ${FREE_GB} GB free, require >= ${MIN_GB} GB"
fi

mkdir -p "$BUILD_DIR" "$CHROMIUM_DIR"

# 1. Fetch & pin depot_tools
if [[ ! -d "$DEPOT_TOOLS_DIR/.git" ]]; then
  log "Cloning depot_tools..."
  git clone https://chromium.googlesource.com/chromium/tools/depot_tools.git "$DEPOT_TOOLS_DIR"
fi
git -C "$DEPOT_TOOLS_DIR" fetch origin
git -C "$DEPOT_TOOLS_DIR" checkout --detach "$DEPOT_TOOLS_COMMIT"
ensure_depot_tools_in_path
if [[ ! -f "$DEPOT_TOOLS_DIR/python3_bin_reldir.txt" ]]; then
  log "Bootstrapping depot_tools..."
  "$DEPOT_TOOLS_DIR/ensure_bootstrap"
fi

# 2. Write minimal .gclient for Chromium + CEF build (skip NaCl & PGO profiles)
cat >"$CHROMIUM_DIR/.gclient" <<EOF
solutions = [
  {
    "name": "src",
    "url": "https://chromium.googlesource.com/chromium/src.git",
    "managed": False,
    "custom_deps": {},
    "custom_vars": {
      "checkout_nacl": False,
      "checkout_pgo_profiles": False,
      "checkout_src_internal": False,
    },
  },
]
EOF

# 3. Shallow fetch Chromium src at pinned tag
if [[ ! -d "$SRC_DIR/.git" ]]; then
  log "Cloning Chromium $CHROMIUM_VERSION (shallow --depth=1)..."
  git clone --depth=1 --branch "$CHROMIUM_VERSION" \
    https://chromium.googlesource.com/chromium/src.git "$SRC_DIR"
else
  log "Updating existing Chromium checkout to tag $CHROMIUM_VERSION..."
  git -C "$SRC_DIR" fetch --depth=1 origin "refs/tags/$CHROMIUM_VERSION:refs/tags/$CHROMIUM_VERSION"
  git -C "$SRC_DIR" checkout --force "refs/tags/$CHROMIUM_VERSION"
fi

# 4. Sync Chromium third_party deps shallowly via gclient
log "Running gclient sync (--no-history --nohooks)..."
(
  cd "$CHROMIUM_DIR"
  gclient sync --no-history --nohooks --with_branch_heads --with_tags --delete_unversioned_trees
)

# 5. Fetch CEF inside chromium/src/cef
if [[ ! -d "$CEF_DIR/.git" ]]; then
  log "Cloning CEF into $CEF_DIR..."
  git clone https://github.com/chromiumembedded/cef.git "$CEF_DIR"
fi
git -C "$CEF_DIR" fetch origin
git -C "$CEF_DIR" checkout --force "$CEF_COMMIT"

# 6. Run gclient hooks and apply CEF's baseline Chromium patches
log "Running gclient runhooks..."
(
  cd "$CHROMIUM_DIR"
  gclient runhooks
)

log "Preparing clean slat-cef-base baseline inside $SRC_DIR..."
if git -C "$SRC_DIR" rev-parse --verify slat-cef-base >/dev/null 2>&1; then
  git -C "$SRC_DIR" checkout --force slat-cef-base
  git -C "$SRC_DIR" reset --hard slat-cef-base
else
  (
    cd "$CEF_DIR"
    python3 tools/version_manager.py -u --fast-check
    python3 tools/patcher.py
  )
  # Snapshot CEF's baseline changes so 02-apply-patches.sh can reset deterministically.
  git -C "$SRC_DIR" add -A
  if ! git -C "$SRC_DIR" diff --cached --quiet; then
    git -C "$SRC_DIR" \
      -c user.name="slat-chromium" \
      -c user.email="noreply@slat.local" \
      commit -m "Baseline CEF $CEF_VERSION patches on Chromium $CHROMIUM_VERSION"
  fi
  git -C "$SRC_DIR" tag -f slat-cef-base
fi

log "Fetch complete. Baseline tagged as slat-cef-base in $SRC_DIR."
