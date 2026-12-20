# slat-chromium

Helium-inspired Chromium **158** (`158.0.8127.108`) + **CEF 158.0.7** patchset overlay and reproducible Apple Silicon (`arm64`) framework builder for **[Slat](https://github.com/xchrisbailey/slat)**.

## Architecture

Instead of vendoring Chromium's multi-gigabyte git history, `slat-chromium` stores:

- `versions.toml`: Pinned Chromium tag/revision, CEF commit, `depot_tools` commit, and release tag.
- `gn/args.macos-arm64.gn`: Reproducible official Apple Silicon build flags (`proprietary_codecs = true`, `ffmpeg_branding = "Chrome"`, HEVC VideoToolbox HW decode, zero debug symbols, `enable_reporting = false`, `enable_widevine = true`).
- `patches/`: Ordered quilt-style patch series applied cleanly on top of CEF's patched Chromium tree:
  - `00-ungoogled/` — Domain substitution & compile-time telemetry/Google endpoint stripping
  - `10-helium-privacy/` — Per-origin/session anti-fingerprinting farbling & tracking defenses
  - `20-slat-osr/` — OSR `IOSurface` frame pacing, resize-generation sync, & framework slimming
  - `30-slat-features/` — Per-Space container helpers & opt-in CDM readiness
- `scripts/01-fetch.sh`..`06-release.sh`: End-to-end fetch, patch, build, package, verify, and GitHub Release scripts.

## Prerequisites (macOS Apple Silicon)

- Xcode + Command Line Tools
- `git`, `python3`, `ninja`, `zstd`, `gh` (for publishing releases), optional `sccache`
- At least **150 GB** free disk space under `SLAT_CHROMIUM_BUILD_DIR` (defaults to `~/Library/Caches/slat-chromium`)

## Usage

```bash
./scripts/01-fetch.sh --dry-run   # verify tools & disk space
./scripts/01-fetch.sh             # shallow Chromium + CEF sync into $SLAT_CHROMIUM_BUILD_DIR
./scripts/02-apply-patches.sh     # reset to slat-cef-base and apply patches/
./scripts/03-build.sh             # build arm64 Chromium Embedded Framework.framework
./scripts/04-package.sh           # pack dist/*.tar.zst + .sha256 + manifest.json
./scripts/05-verify.sh            # run automated verification probes against Slat
./scripts/06-release.sh           # publish tarball + checksum to GitHub Releases
```

Strict ABI rule: custom builds preserve CEF **158.0.7** C-API ABI compatibility so `slat-engine` (`cef = "=158.1.0"`) loads the framework drop-in.
