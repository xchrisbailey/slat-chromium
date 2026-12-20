#!/usr/bin/env bash
set -euo pipefail

# Verifies packaged tarball checksum, arm64 Mach-O integrity, de-Googled endpoints,
# and optional live slat-engine codec + 60s zero-telemetry startup network & pref probes.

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

UNPACKED_MB="$(du -sm "$FW" | awk '{print $1}')"
TARBALL_BYTES="$(stat -f '%z' "$TARBALL_PATH")"
log "Framework size: ${UNPACKED_MB} MB unpacked (${TARBALL_BYTES} bytes compressed vs Phase 1 baseline: 295 MB / 109907148 bytes)"
[[ "$UNPACKED_MB" -lt 295 ]] || die "Expected slimmed framework < 295 MB, got ${UNPACKED_MB} MB"

log "Auditing binary strings for neutralized Google endpoints..."
for expected in \
  "https://slat.invalid/service/update2/json" \
  "https://slat.invalid/v4" \
  "http://slat.invalid/time/1/current"; do
  LC_ALL=C grep -a -F -q "$expected" "$BIN" || die "Expected neutralized endpoint missing in $BIN: $expected"
done
for forbidden in \
  "https://update.googleapis.com/service/update2/json" \
  "https://clientservices.googleapis.com/chrome-variations/seed" \
  "https://safebrowsing.googleapis.com/v4" \
  "https://safebrowsing.googleapis.com/v5" \
  "http://clients2.google.com/time/1/current"; do
  if LC_ALL=C grep -a -F -q "$forbidden" "$BIN"; then
    die "Forbidden Google endpoint still present in $BIN: $forbidden"
  fi
done
log "Binary endpoint audit PASSED."

if [[ -n "${SLAT_REPO_DIR:-}" && -d "$SLAT_REPO_DIR" ]]; then
  log "Building Slat Engine.app against $VERIFY_DIR..."
  CEF_PATH="$VERIFY_DIR" "$SLAT_REPO_DIR/scripts/build-engine-bundle.sh"

  ENGINE_BIN="$SLAT_REPO_DIR/target/debug/Slat Engine.app/Contents/MacOS/slat-engine"
  [[ -x "$ENGINE_BIN" ]] || die "Missing rebuilt slat-engine at $ENGINE_BIN"

  log "Probing live slat-engine (codec support)..."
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

  log "Running live rapid-resize IOSurface sync & cold-start benchmark..."
  (cd "$SLAT_REPO_DIR" && SLAT_ENGINE_BIN="$ENGINE_BIN" cargo test -p slat-app --lib live_rapid_resize_iosurface_zero_stale_frames -- --ignored --nocapture)
  log "Rapid-resize IOSurface sync benchmark PASSED."

  log "Running live per-Space isolated container cookie & localStorage isolation test..."
  (cd "$SLAT_REPO_DIR" && SLAT_ENGINE_BIN="$ENGINE_BIN" cargo test -p slat-app --lib live_per_space_container_cookie_and_storage_isolation -- --ignored --nocapture)
  log "Per-Space isolated container test PASSED."

  log "Probing opt-in --widevine-cdm-path hook..."
  python3 - "$ENGINE_BIN" <<'PY'
import json, os, shutil, socket, subprocess, sys, tempfile, time

engine_bin = sys.argv[1]
tmp = tempfile.mkdtemp(prefix="slat-wv-probe-")
sock_path = os.path.join(tmp, "wv.sock")
prof_dir = os.path.join(tmp, "prof")
wv_dir = os.path.join(tmp, "widevine")
os.makedirs(os.path.join(wv_dir, "_platform_specific", "mac_arm64"), exist_ok=True)
with open(os.path.join(wv_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump({"name": "WidevineCdm", "version": "4.10.2710.0", "x-cdm-codecs": "vp8,vp09,av01,avc1", "x-cdm-module-versions": "4", "x-cdm-interface-versions": "10", "x-cdm-host-versions": "10"}, f)
with open(os.path.join(wv_dir, "_platform_specific", "mac_arm64", "libwidevinecdm.dylib"), "wb") as f:
    f.write(b"")

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(1)
srv.settimeout(12.0)
proc = subprocess.Popen(
    [engine_bin, "--socket", sock_path, "--profile-dir", prof_dir, "--widevine-cdm-path", wv_dir],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
try:
    conn, _ = srv.accept()
    conn.sendall((json.dumps({"type": "hello", "mach_service": "dev.slat.verify.none", "profile_dir": prof_dir, "filter_dir": tmp, "widevine_cdm_path": wv_dir}) + "\n").encode())
    conn.sendall((json.dumps({"type": "create_slat", "slat_id": 1, "url": "about:blank", "width_pt": 800.0, "height_pt": 600.0, "scale": 2.0, "container_id": "wv"}) + "\n").encode())
    time.sleep(1.5)
    assert proc.poll() is None, "slat-engine exited unexpectedly with --widevine-cdm-path"
    conn.sendall((json.dumps({"type": "shutdown"}) + "\n").encode())
    _, stderr_text = proc.communicate(timeout=8)
    assert proc.returncode == 0, f"Unexpected exit code {proc.returncode}: {stderr_text}"
finally:
    srv.close()
    shutil.rmtree(tmp, ignore_errors=True)
PY
  log "Opt-in --widevine-cdm-path hook smoke PASSED."

  log "Probing anti-fingerprinting farbling, Turnstile API, tracking-param stripping, and :shield bypass..."
  python3 - "$ENGINE_BIN" <<'PY'
import http.server, json, os, shutil, socket, socketserver, subprocess, sys, tempfile, threading, time

engine_bin = sys.argv[1]

PROBE_HTML = """<!doctype html>
<html><head><meta charset="utf-8"><title>init</title></head><body>
<script>
function fnv1a(arr) {
  let h = 2166136261 >>> 0;
  for (let i = 0; i < arr.length; i++) {
    h ^= (arr[i] & 0xff);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h >>> 0;
}
function strHash(s) {
  let h = 2166136261 >>> 0;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i) & 0xff;
    h = Math.imul(h, 16777619) >>> 0;
  }
  return h >>> 0;
}
(async () => {
  const c = document.createElement('canvas');
  c.width = 64; c.height = 32;
  const ctx = c.getContext('2d');
  ctx.fillStyle = '#336699';
  ctx.fillRect(2, 2, 60, 28);
  ctx.fillStyle = '#ff9900';
  ctx.font = '14px sans-serif';
  ctx.fillText('SlatFP', 8, 20);
  const imgDataHash = fnv1a(ctx.getImageData(0, 0, 64, 32).data);
  const dataUrlHash = strHash(c.toDataURL('image/png'));

  let audioHash = 0;
  try {
    const ac = new OfflineAudioContext(1, 512, 44100);
    const osc = ac.createOscillator();
    osc.type = 'triangle';
    osc.frequency.value = 440;
    osc.connect(ac.destination);
    osc.start(0);
    const rendered = await ac.startRendering();
    const ch = rendered.getChannelData(0);
    const bytes = new Uint8Array(ch.buffer, ch.byteOffset, ch.byteLength);
    audioHash = fnv1a(bytes);
  } catch (e) {
    audioHash = -1;
  }

  let webgl = null;
  try {
    const gc = document.createElement('canvas');
    gc.width = 16; gc.height = 16;
    const gl = gc.getContext('webgl');
    if (gl) {
      gl.clearColor(0.25, 0.5, 0.75, 1.0);
      gl.clear(gl.COLOR_BUFFER_BIT);
      const px = new Uint8Array(16 * 16 * 4);
      gl.readPixels(0, 0, 16, 16, gl.RGBA, gl.UNSIGNED_BYTE, px);
      const dbg = gl.getExtension('WEBGL_debug_renderer_info');
      webgl = {
        pixels: fnv1a(px),
        vendor: dbg ? gl.getParameter(dbg.UNMASKED_VENDOR_WEBGL) : null,
        renderer: dbg ? gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL) : null,
      };
    }
  } catch (e) {}

  let localFontsBlocked = false;
  if (typeof window.queryLocalFonts === 'function') {
    try {
      await window.queryLocalFonts();
    } catch (e) {
      localFontsBlocked = true;
    }
  } else {
    localFontsBlocked = true;
  }

  const out = {
    host: location.hostname,
    search: location.search,
    hash: location.hash,
    imgDataHash,
    dataUrlHash,
    audioHash,
    hw: navigator.hardwareConcurrency,
    mem: navigator.deviceMemory,
    webgl,
    localFontsBlocked,
    hasPrivateToken: typeof document.hasPrivateToken === 'function',
    nonce: Math.random().toString(36).slice(2),
  };
  document.title = 'FP:' + JSON.stringify(out);
})();
</script></body></html>
"""

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = PROBE_HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass

httpd = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = httpd.server_address[1]
srv_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
srv_thread.start()

class EngineSession:
    def __init__(self):
        self.tmp = tempfile.mkdtemp(prefix="slat-fp-")
        self.sock_path = os.path.join(self.tmp, "fp.sock")
        self.prof_dir = os.path.join(self.tmp, "prof")
        self.srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv.bind(self.sock_path)
        self.srv.listen(1)
        self.srv.settimeout(15.0)
        self.proc = subprocess.Popen(
            [engine_bin, "--socket", self.sock_path, "--profile-dir", self.prof_dir],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.conn, _ = self.srv.accept()
        self.conn.settimeout(12.0)
        self.buf = ""
        self.send({"type": "hello", "mach_service": "dev.slat.verify.none", "profile_dir": self.prof_dir, "filter_dir": self.tmp})

    def send(self, obj):
        self.conn.sendall((json.dumps(obj) + "\n").encode())

    def next_fp(self, timeout=12.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            data = self.conn.recv(4096)
            if not data:
                break
            self.buf += data.decode(errors="replace")
            while "\n" in self.buf:
                line, self.buf = self.buf.split("\n", 1)
                ev = json.loads(line)
                title = ev.get("title") or ""
                if title.startswith("FP:"):
                    return json.loads(title[3:])
        raise AssertionError("Timed out waiting for FP: probe title")

    def close(self):
        try:
            self.send({"type": "shutdown"})
        except Exception:
            pass
        try:
            self.proc.communicate(timeout=6)
        except Exception:
            self.proc.kill()
            self.proc.communicate()
        self.srv.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

try:
    s1 = EngineSession()
    try:
        s1.send({"type": "create_slat", "slat_id": 1, "url": f"http://127.0.0.1:{port}/probe?s=1", "width_pt": 800.0, "height_pt": 600.0, "scale": 2.0})
        fp_a1 = s1.next_fp()
        s1.send({"type": "navigate", "slat_id": 1, "url": f"http://127.0.0.1:{port}/probe?s=2"})
        fp_a2 = s1.next_fp()

        assert fp_a1["imgDataHash"] == fp_a2["imgDataHash"], f"Canvas getImageData unstable within session/origin: {fp_a1} vs {fp_a2}"
        assert fp_a1["dataUrlHash"] == fp_a2["dataUrlHash"], f"Canvas toDataURL unstable within session/origin: {fp_a1} vs {fp_a2}"
        assert fp_a1["audioHash"] > 0 and fp_a1["audioHash"] == fp_a2["audioHash"], f"Audio hash invalid/unstable: {fp_a1} vs {fp_a2}"
        assert fp_a1["hw"] in (4, 8), f"Unexpected hardwareConcurrency: {fp_a1['hw']}"
        assert fp_a1["mem"] in (4, 8), f"Unexpected deviceMemory: {fp_a1['mem']}"
        assert fp_a1["localFontsBlocked"], f"Expected queryLocalFonts blocked when shield ON: {fp_a1}"
        assert fp_a1["hasPrivateToken"], f"Expected PrivateStateTokens API preserved for Turnstile: {fp_a1}"
        if fp_a1["webgl"]:
            assert fp_a1["webgl"] == fp_a2["webgl"], "WebGL unstable within same session/origin"
            assert fp_a1["webgl"]["vendor"] == "Google Inc. (Apple)", fp_a1["webgl"]
            assert fp_a1["webgl"]["renderer"] == "ANGLE (Apple, Apple GPU, OpenGL 4.1)", fp_a1["webgl"]

        s1.send({"type": "navigate", "slat_id": 1, "url": f"http://localhost:{port}/probe?s=3"})
        fp_other = s1.next_fp()
        assert fp_other["host"] == "localhost", fp_other
        assert fp_other["imgDataHash"] != fp_a1["imgDataHash"], f"Expected distinct Canvas hash across localhost vs 127.0.0.1: {fp_other}"
        assert fp_other["audioHash"] != fp_a1["audioHash"], f"Expected distinct Audio hash across localhost vs 127.0.0.1: {fp_other}"

        s1.send({"type": "navigate", "slat_id": 1, "url": f"http://127.0.0.1:{port}/probe?utm_source=test&keep=1&fbclid=abc&gclid=xyz#frag"})
        fp_track = s1.next_fp()
        assert fp_track["search"] == "?keep=1", f"Tracking params not stripped: {fp_track['search']}"
        assert fp_track["hash"] == "#frag", f"Fragment lost after stripping: {fp_track['hash']}"

        s1.send({"type": "set_site_shield", "host": "127.0.0.1", "enabled": False})
        fp_off1 = s1.next_fp()
        assert fp_off1["imgDataHash"] != fp_a1["imgDataHash"], f":shield OFF did not disable canvas farbling: {fp_off1} vs {fp_a1}"
        assert fp_off1["audioHash"] != fp_a1["audioHash"], f":shield OFF did not disable audio farbling: {fp_off1} vs {fp_a1}"
    finally:
        s1.close()

    s2 = EngineSession()
    try:
        s2.send({"type": "create_slat", "slat_id": 1, "url": f"http://127.0.0.1:{port}/probe?s=4", "width_pt": 800.0, "height_pt": 600.0, "scale": 2.0})
        fp_s2 = s2.next_fp()
        assert fp_s2["imgDataHash"] != fp_a1["imgDataHash"], f"Expected distinct Canvas hash across sessions: {fp_s2} vs {fp_a1}"
        assert fp_s2["audioHash"] != fp_a1["audioHash"], f"Expected distinct Audio hash across sessions: {fp_s2} vs {fp_a1}"

        s2.send({"type": "set_site_shield", "host": "127.0.0.1", "enabled": False})
        fp_off2 = s2.next_fp()
        assert fp_off2["imgDataHash"] == fp_off1["imgDataHash"], f"Shield OFF baseline mismatch across sessions: {fp_off2} vs {fp_off1}"
        assert fp_off2["audioHash"] == fp_off1["audioHash"], f"Shield OFF audio baseline mismatch across sessions: {fp_off2} vs {fp_off1}"
    finally:
        s2.close()
finally:
    httpd.shutdown()
    httpd.server_close()

print("Fingerprint, Turnstile, tracking-param, and :shield probe PASSED:", {
    "s1_canvas": fp_a1["imgDataHash"],
    "s1_localhost_canvas": fp_other["imgDataHash"],
    "s2_canvas": fp_s2["imgDataHash"],
    "unfarbled_canvas": fp_off1["imgDataHash"],
    "hw": fp_a1["hw"],
    "mem": fp_a1["mem"],
    "turnstile_api": fp_a1["hasPrivateToken"],
})
PY
  log "Anti-fingerprinting, Turnstile, tracking-param, and :shield probe PASSED."

  NET_AUDIT_SECS="${SLAT_NET_AUDIT_SECS:-60}"
  log "Running ${NET_AUDIT_SECS}s cold-boot + idle startup network & pref audit..."
  python3 - "$ENGINE_BIN" "$NET_AUDIT_SECS" <<'PY'
import json, os, shutil, socket, subprocess, sys, tempfile, time

engine_bin = sys.argv[1]
audit_secs = int(sys.argv[2])
tmp = tempfile.mkdtemp(prefix="slat-net-audit-")
sock_path = os.path.join(tmp, "audit.sock")
prof_dir = os.path.join(tmp, "prof")
netlog_path = os.path.join(tmp, "netlog.json")

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(1)
srv.settimeout(15.0)

def tree_pids(root):
    out = subprocess.check_output(["ps", "-Ao", "pid=,ppid="], text=True)
    children = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2:
            p, pp = int(parts[0]), int(parts[1])
            children.setdefault(pp, []).append(p)
    res, stack = set(), [root]
    while stack:
        cur = stack.pop()
        if cur not in res:
            res.add(cur)
            stack.extend(children.get(cur, []))
    return sorted(res)

proc = subprocess.Popen(
    [engine_bin, "--socket", sock_path, "--profile-dir", prof_dir, f"--log-net-log={netlog_path}"],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
observed_sockets = []
stderr_text = ""
try:
    conn, _ = srv.accept()
    conn.sendall((json.dumps({
        "type": "hello",
        "mach_service": "dev.slat.verify.none",
        "profile_dir": prof_dir,
        "filter_dir": tmp,
    }) + "\n").encode())
    conn.sendall((json.dumps({
        "type": "create_slat",
        "slat_id": 1,
        "url": "about:blank",
        "width_pt": 800.0,
        "height_pt": 600.0,
        "scale": 2.0,
    }) + "\n").encode())

    deadline = time.time() + audit_secs
    while time.time() < deadline:
        pids = tree_pids(proc.pid)
        if pids:
            res = subprocess.run(
                ["lsof", "-nP", "-i", "-a", "-p", ",".join(map(str, pids))],
                capture_output=True,
                text=True,
            )
            if res.stdout.strip():
                observed_sockets.append(res.stdout.strip())
                break
        time.sleep(1.0)

    conn.sendall((json.dumps({"type": "shutdown"}) + "\n").encode())
    _, stderr_text = proc.communicate(timeout=10)
finally:
    srv.close()

assert not observed_sockets, f"Unsolicited network sockets observed during startup/idle:\n{observed_sockets[0]}"
assert "failed setting pref" not in stderr_text, f"Pref failure in stderr:\n{stderr_text}"
assert "preference readback mismatch" not in stderr_text, f"Pref readback mismatch in stderr:\n{stderr_text}"

assert os.path.exists(netlog_path), f"Missing netlog file at {netlog_path}"
with open(netlog_path, "r", encoding="utf-8") as f:
    netlog = json.load(f)

bad_events = []
for ev in netlog.get("events", []):
    params = ev.get("params") or {}
    if any(k in params for k in ("url", "host", "hostname")):
        bad_events.append(params)

assert not bad_events, f"Unsolicited NetLog host/URL activity observed: {bad_events}"
shutil.rmtree(tmp, ignore_errors=True)
print(f"Network & pref audit PASSED ({audit_secs}s idle, 0 sockets, 0 NetLog hosts, 0 pref errors).")
PY
  log "Cold-boot + ${NET_AUDIT_SECS}s startup network & pref audit PASSED."
else
  log "SLAT_REPO_DIR unset; skipping live slat-engine probes."
fi

log "Verification complete."