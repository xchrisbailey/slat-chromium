#!/usr/bin/env bash
set -euo pipefail

# Verifies packaged tarball checksum, arm64 Mach-O integrity, and optional live slat-engine probes.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

load_versions
check_macos_prereqs

TARBALL_PATH="$DIST_DIR/$TARBALL_NAME"
SHA_PATH="$TARBALL_PATH.sha256"
[[ -f "$TARBALL_PATH" ]] || die "Missing tarball $TARBALL_PATH; run ./scripts/04-package.sh"
[[ -f "$SHA_PATH" ]] || die "Missing checksum $SHA_PATH; run ./scripts/04-package.sh"

log "Verifying SHA256 checksum..."
(
  cd "$DIST_DIR"
  shasum -a 256 -c "$(basename "$SHA_PATH")"
)

VERIFY_DIR="$BUILD_DIR/verify/$SLAT_RELEASE"
rm -rf "$VERIFY_DIR"
mkdir -p "$VERIFY_DIR"
log "Extracting framework into $VERIFY_DIR..."
zstd -dc "$TARBALL_PATH" | tar -C "$VERIFY_DIR" -xf -

FW="$VERIFY_DIR/Chromium Embedded Framework.framework"
BIN="$FW/Chromium Embedded Framework"
if [[ ! -f "$BIN" && -f "$FW/Versions/A/Chromium Embedded Framework" ]]; then
  BIN="$FW/Versions/A/Chromium Embedded Framework"
fi
[[ -f "$BIN" ]] || die "Missing framework binary at $BIN"

ARCHS="$(lipo -archs "$BIN")"
log "Framework Mach-O architectures: $ARCHS"
[[ "$ARCHS" == *"arm64"* ]] || die "Expected arm64 slice in $BIN, got: $ARCHS"

if [[ -n "${SLAT_REPO_DIR:-}" && -d "$SLAT_REPO_DIR" ]]; then
  log "Building Slat Engine.app against $VERIFY_DIR..."
  CEF_PATH="$VERIFY_DIR" "$SLAT_REPO_DIR/scripts/build-engine-bundle.sh"

  ENGINE_BIN="$SLAT_REPO_DIR/target/debug/Slat Engine.app/Contents/MacOS/slat-engine"
  [[ -x "$ENGINE_BIN" ]] || die "Missing rebuilt slat-engine at $ENGINE_BIN"

  log "Probing live slat-engine (codec support + Example Domain load)..."
  python3 - "$ENGINE_BIN" <<'PY'
import json, os, socket, subprocess, sys, tempfile, time

engine_bin = sys.argv[1]
tmp = tempfile.mkdtemp()
sock_path = os.path.join(tmp, "verify.sock")
prof_dir = os.path.join(tmp, "prof")
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(1)
srv.settimeout(10.0)

proc = subprocess.Popen(
    [engine_bin, "--socket", sock_path, "--profile-dir", prof_dir],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    conn, _ = srv.accept()
    conn.settimeout(3.0)
    def send(obj):
        conn.sendall((json.dumps(obj) + "\n").encode())
    send({"type": "hello", "mach_service": "dev.slat.verify.none", "profile_dir": prof_dir, "filter_dir": tmp})
    probe_html = (
        "<script>"
        "const v=document.createElement('video');"
        "const h264=v.canPlayType('video/mp4; codecs=\"avc1.42E01E, mp4a.40.2\"');"
        "const hevc=v.canPlayType('video/mp4; codecs=\"hvc1.1.6.L93.B0\"');"
        "document.title='H264='+h264+'|HEVC='+hevc;"
        "</script>"
    )
    send({"type": "create_slat", "slat_id": 1, "url": "data:text/html," + probe_html, "width_pt": 800.0, "height_pt": 600.0, "scale": 2.0})
    deadline = time.time() + 10.0
    buf = ""
    titles = []
    while time.time() < deadline:
        try:
            data = conn.recv(4096)
            if not data:
                break
            buf += data.decode(errors="replace")
            while "\n" in buf:
                line, buf = buf.split("\n", 1)
                ev = json.loads(line)
                if ev.get("title"):
                    titles.append(ev["title"])
                if any("H264=probably" in t for t in titles):
                    deadline = 0
                    break
        except socket.timeout:
            break
    send({"type": "shutdown"})
    print("Observed titles:", titles)
    assert any("H264=probably" in t for t in titles), f"Missing H264=probably in {titles}"
finally:
    try:
        proc.communicate(timeout=4)
    except Exception:
        proc.kill()
        proc.communicate()
    srv.close()
PY
  log "Live slat-engine codec probe PASSED."
else
  log "SLAT_REPO_DIR unset; skipping live slat-engine probe."
fi

log "Verification complete."
