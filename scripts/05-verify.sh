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