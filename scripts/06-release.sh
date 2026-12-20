#!/usr/bin/env bash
set -euo pipefail

# Publishes packaged dist tarball, .sha256, and manifest.json to GitHub Releases on xchrisbailey/slat-chromium.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

load_versions
require_cmd gh

TARBALL_PATH="$DIST_DIR/$TARBALL_NAME"
SHA_PATH="$TARBALL_PATH.sha256"
MANIFEST_PATH="$DIST_DIR/manifest-${SLAT_RELEASE}.json"

[[ -f "$TARBALL_PATH" ]] || die "Missing $TARBALL_PATH; run ./scripts/04-package.sh first"
[[ -f "$SHA_PATH" ]] || die "Missing $SHA_PATH; run ./scripts/04-package.sh first"
[[ -f "$MANIFEST_PATH" ]] || die "Missing $MANIFEST_PATH; run ./scripts/04-package.sh first"

SHA256_VALUE="$(awk '{print $1}' "$SHA_PATH")"
NOTES="Custom Slat Chromium $CHROMIUM_VERSION / CEF $CEF_VERSION arm64 framework build ($SLAT_RELEASE).

- SHA256: \`$SHA256_VALUE\`
- Chromium: \`$CHROMIUM_VERSION\` (\`$CHROMIUM_REVISION\`)
- CEF: \`$CEF_VERSION\` (\`$CEF_COMMIT\`)
"

if gh release view "$SLAT_RELEASE" --repo xchrisbailey/slat-chromium >/dev/null 2>&1; then
  log "Updating existing GitHub release $SLAT_RELEASE..."
  gh release upload "$SLAT_RELEASE" --repo xchrisbailey/slat-chromium --clobber \
    "$TARBALL_PATH" "$SHA_PATH" "$MANIFEST_PATH"
else
  log "Creating GitHub release $SLAT_RELEASE..."
  gh release create "$SLAT_RELEASE" --repo xchrisbailey/slat-chromium \
    --title "Slat CEF $CEF_VERSION ($SLAT_RELEASE)" \
    --notes "$NOTES" \
    "$TARBALL_PATH" "$SHA_PATH" "$MANIFEST_PATH"
fi

log "Published release $SLAT_RELEASE cleanly."
