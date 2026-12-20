#!/usr/bin/env bash
set -euo pipefail

# Strips unused SwiftShader/non-English locales, packages Chromium Embedded Framework.framework
# into dist/*.tar.zst, and generates .sha256 + manifest.json.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

load_versions
check_macos_prereqs

FRAMEWORK_SRC="$OUT_DIR/Chromium Embedded Framework.framework"
if [[ ! -d "$FRAMEWORK_SRC" ]]; then
  FRAMEWORK_SRC="$(find "$OUT_DIR" -maxdepth 4 -type d -name "Chromium Embedded Framework.framework" | head -n 1 || true)"
fi
[[ -d "${FRAMEWORK_SRC:-}" ]] || die "Built framework not found in $OUT_DIR; run ./scripts/03-build.sh first"

STAGE_DIR="$BUILD_DIR/stage/$SLAT_RELEASE"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR" "$DIST_DIR"

FRAMEWORK_DST="$STAGE_DIR/Chromium Embedded Framework.framework"
log "Copying framework into staging directory..."
ditto "$FRAMEWORK_SRC" "$FRAMEWORK_DST"

# Trim optional SwiftShader/Vulkan fallback, WebUI code cache, and non-English locales
# (handles both flat & Versions/A layouts).
for lib_dir in "$FRAMEWORK_DST/Libraries" "$FRAMEWORK_DST/Versions/A/Libraries"; do
  if [[ -d "$lib_dir" && ! -L "$lib_dir" ]]; then
    rm -f \
      "$lib_dir/libvk_swiftshader.dylib" \
      "$lib_dir/vk_swiftshader_icd.json" \
      "$lib_dir/libvulkan.dylib"
  fi
done
for res_dir in "$FRAMEWORK_DST/Resources" "$FRAMEWORK_DST/Versions/A/Resources"; do
  if [[ -d "$res_dir" && ! -L "$res_dir" ]]; then
    rm -f "$res_dir"/webui_code_cache*.pak
    find "$res_dir" -maxdepth 1 -type d -name "*.lproj" ! -name "en.lproj" ! -name "en_US.lproj" -exec rm -rf {} +
  fi
done

TARBALL_PATH="$DIST_DIR/$TARBALL_NAME"
SHA_PATH="$TARBALL_PATH.sha256"
MANIFEST_PATH="$DIST_DIR/manifest-${SLAT_RELEASE}.json"

log "Compressing $TARBALL_NAME with zstd..."
tar -C "$STAGE_DIR" -cf - "Chromium Embedded Framework.framework" | zstd -19 -T0 -f -o "$TARBALL_PATH"

(
  cd "$DIST_DIR"
  shasum -a 256 "$TARBALL_NAME" >"$(basename "$SHA_PATH")"
)

SHA256_VALUE="$(awk '{print $1}' "$SHA_PATH")"
GN_HASH="$(shasum -a 256 "$GN_ARGS_FILE" | awk '{print $1}')"
PATCHSET_SHA="$(git -C "$SLAT_CHROMIUM_ROOT" rev-parse HEAD 2>/dev/null || echo "uncommitted")"
SIZE_BYTES="$(stat -f '%z' "$TARBALL_PATH")"
UNPACKED_MB="$(du -sm "$FRAMEWORK_DST" | awk '{print $1}')"

python3 - "$MANIFEST_PATH" "$CHROMIUM_VERSION" "$CHROMIUM_REVISION" "$CEF_VERSION" "$CEF_COMMIT" "$SLAT_RELEASE" "$TARGET_ARCH" "$TARBALL_NAME" "$SHA256_VALUE" "$GN_HASH" "$PATCHSET_SHA" "$SIZE_BYTES" "$UNPACKED_MB" <<'PY'
import json, sys, datetime
(
    out_path,
    chrom_ver,
    chrom_rev,
    cef_ver,
    cef_commit,
    slat_rel,
    arch,
    tarball,
    sha256,
    gn_hash,
    patch_sha,
    size_bytes,
    unpacked_mb,
) = sys.argv[1:]
manifest = {
    "slat_release": slat_rel,
    "target_arch": arch,
    "chromium_version": chrom_ver,
    "chromium_revision": chrom_rev,
    "cef_version": cef_ver,
    "cef_commit": cef_commit,
    "tarball": tarball,
    "sha256": sha256,
    "tarball_bytes": int(size_bytes),
    "unpacked_framework_mb": int(unpacked_mb),
    "gn_args_sha256": gn_hash,
    "patchset_commit": patch_sha,
    "built_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
}
with open(out_path, "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PY

rm -rf "$STAGE_DIR"
log "Packaged: $TARBALL_PATH ($SIZE_BYTES bytes, framework ${UNPACKED_MB} MB)"
log "SHA256:   $SHA256_VALUE"
log "Manifest: $MANIFEST_PATH"
