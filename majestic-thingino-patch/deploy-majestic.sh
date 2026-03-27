#!/usr/bin/env bash
# deploy-majestic.sh — Download, patch, and deploy OpenIPC majestic to a Wyze Cam V3
# running Thingino firmware.
#
# Usage:
#   ./deploy-majestic.sh [--camera HOST] [--mode tmp|permanent] [--no-download]
#
# Defaults:
#   --camera  root@wyzecam-v3-5.lan
#   --mode    tmp          (runs majestic entirely from /tmp; lost on reboot)
#   --mode    permanent    (installs to /opt; survives reboot) [STUB - not yet implemented]
#   --no-download          reuse ./cache/openipc.t31-nor-lite.tgz if it exists
#
# Requirements (macOS):
#   brew install squashfs  # provides unsquashfs
#   python3                # for binary patching
#   ssh access to camera   # pre-shared key, no password prompt

set -euo pipefail

# ── configuration ────────────────────────────────────────────────────────────

CAMERA="${CAMERA:-root@wyzecam-v3-5.lan}"
MODE="tmp"
NO_DOWNLOAD=0

FIRMWARE_URL="https://github.com/OpenIPC/firmware/releases/download/latest/openipc.t31-nor-lite.tgz"
FIRMWARE_FILE="openipc.t31-nor-lite.tgz"

# MD5 of majestic binary we validated — warn (don't fail) if it differs so
# that newer builds still work while alerting the user to re-test patches.
KNOWN_MAJESTIC_MD5="d1cf8a3a450537f6df2e386c63c5fda2"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_DIR="$SCRIPT_DIR/cache"
WORK_DIR=""

# ── argument parsing ──────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --camera) CAMERA="$2"; shift 2 ;;
        --mode)   MODE="$2";   shift 2 ;;
        --no-download) NO_DOWNLOAD=1; shift ;;
        *) echo "Unknown argument: $1"; exit 1 ;;
    esac
done

if [[ "$MODE" != "tmp" && "$MODE" != "permanent" ]]; then
    echo "ERROR: --mode must be 'tmp' or 'permanent'"
    exit 1
fi

# ── helpers ───────────────────────────────────────────────────────────────────

log()  { echo "▶ $*"; }
ok()   { echo "  ✓ $*"; }
warn() { echo "  ⚠ $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

cleanup() { [[ -n "$WORK_DIR" ]] && rm -rf "$WORK_DIR"; }
trap cleanup EXIT

camsh() {
    # Run a command on the camera, echoing it first
    local cmd="$1"
    ssh -o ConnectTimeout=10 "$CAMERA" "$cmd"
}

require_cmd() {
    command -v "$1" &>/dev/null || die "Required command not found: $1 (try: $2)"
}

md5_file() {
    if command -v md5sum &>/dev/null; then
        md5sum "$1" | awk '{print $1}'
    else
        md5 -q "$1"
    fi
}

# ── preflight ─────────────────────────────────────────────────────────────────

log "Preflight checks..."
require_cmd unsquashfs "brew install squashfs"
require_cmd python3    "brew install python3"
require_cmd ssh        "install OpenSSH"

log "Testing SSH to $CAMERA..."
camsh "echo ok" | grep -q ok || die "Cannot SSH to $CAMERA"
ok "SSH connection OK"

# Mode-specific destination prefix (used in later steps)
if [[ "$MODE" == "permanent" ]]; then
    INSTALL_DIR="/opt/majestic-install"
else
    INSTALL_DIR="/tmp"
fi

# ── step 1: download firmware ─────────────────────────────────────────────────

mkdir -p "$CACHE_DIR"
FIRMWARE_PATH="$CACHE_DIR/$FIRMWARE_FILE"

if [[ "$NO_DOWNLOAD" -eq 1 && -f "$FIRMWARE_PATH" ]]; then
    log "Skipping download (--no-download), using $FIRMWARE_PATH"
else
    log "Downloading OpenIPC T31 lite firmware..."
    curl -L --progress-bar -o "$FIRMWARE_PATH" "$FIRMWARE_URL"
    ok "Downloaded: $(du -sh "$FIRMWARE_PATH" | cut -f1)"
fi

# ── step 2: extract rootfs ────────────────────────────────────────────────────

WORK_DIR="$(mktemp -d)"
log "Extracting firmware to $WORK_DIR..."
tar xzf "$FIRMWARE_PATH" -C "$WORK_DIR"

SQUASHFS="$WORK_DIR/rootfs.squashfs.t31"
[[ -f "$SQUASHFS" ]] || die "rootfs.squashfs.t31 not found in firmware archive"

log "Extracting squashfs rootfs..."
ROOTFS="$WORK_DIR/rootfs"
unsquashfs -q -d "$ROOTFS" "$SQUASHFS"
ok "Rootfs extracted"

MAJESTIC_SRC="$ROOTFS/usr/bin/majestic"
[[ -f "$MAJESTIC_SRC" ]] || die "majestic binary not found in rootfs"

# ── step 3: patch majestic binary ─────────────────────────────────────────────

log "Patching majestic binary..."
MAJESTIC_PATCHED="$WORK_DIR/majestic"
python3 "$SCRIPT_DIR/patch_majestic.py" "$MAJESTIC_SRC" "$MAJESTIC_PATCHED"

actual_md5=$(md5_file "$MAJESTIC_SRC")
if [[ "$actual_md5" == "$KNOWN_MAJESTIC_MD5" ]]; then
    ok "Majestic MD5 matches known-good version ($actual_md5)"
else
    warn "Majestic MD5 is $actual_md5 (expected $KNOWN_MAJESTIC_MD5)"
    warn "This is a newer firmware build — patches applied, but please verify the stream works."
fi

# ── step 4: collect libraries ─────────────────────────────────────────────────
#
# We bring OpenIPC versions of these libs because Thingino ships different
# (incompatible) versions:
#   - libjson-c:   Thingino doesn't have .so.5
#   - libz:        Thingino doesn't have .so.1
#   - libogg:      Not on Thingino
#   - libmbedtls:  Thingino has v3.x (.so.21), majestic needs v2.x (.so.13)
#   - libevent:    Not on Thingino
#
# We do NOT bundle libimp/libalog/libsysutils — we use the system versions
# from Thingino because they match the camera's ISP kernel modules.

LIBS=(
    usr/lib/libjson-c.so.5
    usr/lib/libjson-c.so.5.3.0
    usr/lib/libz.so.1
    usr/lib/libz.so.1.3.1
    usr/lib/libogg.so.0
    usr/lib/libogg.so.0.8.5
    usr/lib/libmbedtls.so.13
    usr/lib/libmbedtls.so.2.25.0
    usr/lib/libmbedcrypto.so.6
    usr/lib/libmbedcrypto.so.2.25.0
    usr/lib/libmbedx509.so.1
    usr/lib/libmbedx509.so.2.25.0
    usr/lib/libevent_core-2.2.so.1
    usr/lib/libevent_core-2.2.so.1.0.0
    usr/lib/libevent_extra-2.2.so.1
    usr/lib/libevent_extra-2.2.so.1.0.0
    usr/lib/libevent_pthreads-2.2.so.1
    usr/lib/libevent_pthreads-2.2.so.1.0.0
    usr/lib/libevent_mbedtls-2.2.so.1
    usr/lib/libevent_mbedtls-2.2.so.1.0.0
)

log "Collecting libraries..."
LIBDIR="$WORK_DIR/libs"
mkdir -p "$LIBDIR"
for lib in "${LIBS[@]}"; do
    src="$ROOTFS/$lib"
    if [[ -f "$src" ]]; then
        cp "$src" "$LIBDIR/"
    else
        warn "Library not found in rootfs: $lib"
    fi
done
ok "$(ls "$LIBDIR" | wc -l | tr -d ' ') libraries collected"

# ── step 5: collect sensor configs ───────────────────────────────────────────
#
# The patched binary looks for sensor configs in /tmp/sensor/ and /tmp/sensors/.
# The sensor name is "gc2053" (the _i2c suffix is stripped by the format string patch).
# So it looks for gc2053.yaml in those dirs.

log "Collecting sensor configs..."
SENSORDIR="$WORK_DIR/sensor"
mkdir -p "$SENSORDIR"
for f in "$ROOTFS/etc/sensor/gc2053.yaml" "$ROOTFS/etc/sensor/gc2053-t31.bin"; do
    [[ -f "$f" ]] && cp "$f" "$SENSORDIR/" || warn "Sensor file not found: $f"
done
ok "Sensor configs: $(ls "$SENSORDIR")"

# ── step 6: generate majestic.yaml ───────────────────────────────────────────
#
# Web server on port 8081 (port 80 is occupied by Thingino's httpd).
# RTSP on 554 (freed when prudynt stops).
# Auth uses the camera's Linux root password via crypt_r / /etc/shadow.
# To connect: ffplay -rtsp_transport tcp rtsp://<user>:<pass>@<camera>:554/ch0
# Note: UDP RTP is dropped on WiFi — always use -rtsp_transport tcp.

log "Generating majestic.yaml..."
cat > "$WORK_DIR/majestic.yaml" << 'YAML'
system:
  webPort: 8081
  httpsPort: 8443
  logLevel: info
isp:
  antiFlicker: disabled
image:
  mirror: false
  flip: false
  rotate: 0
  contrast: 50
  hue: 50
  saturation: 50
  luminance: 50
video0:
  enabled: true
  codec: h264
  size: 1920x1080
  fps: 25
  bitrate: 4096
  rcMode: vbr
  gopSize: 1
jpeg:
  enabled: true
  qfactor: 50
  fps: 5
audio:
  enabled: false
rtsp:
  enabled: true
  port: 554
nightMode:
  colorToGray: false
  irCutSingleInvert: false
  lightMonitor: false
motionDetect:
  enabled: false
records:
  enabled: false
watchdog:
  enabled: false
hls:
  enabled: false
YAML
ok "majestic.yaml written"

# ── step 6b: collect web UI assets ───────────────────────────────────────────
#
# majestic is patched to serve from /tmp/www instead of /var/www.
# We bundle the OpenIPC web UI assets so the settings UI works.

log "Collecting web UI assets..."
WWWDIR="$WORK_DIR/www"
cp -r "$ROOTFS/var/www" "$WWWDIR"
ok "Web UI: $(du -sh "$WWWDIR" | cut -f1), $(find "$WWWDIR" -type f | wc -l | tr -d ' ') files"

# haserl is the CGI template engine used by the web UI scripts (#!/usr/bin/haserl)
HASERL_SRC="$ROOTFS/usr/bin/haserl"
[[ -f "$HASERL_SRC" ]] || die "haserl not found in rootfs at $HASERL_SRC"
log "Found haserl: $(du -sh "$HASERL_SRC" | cut -f1)"

# ── step 7: build transfer tarball ────────────────────────────────────────────

log "Building transfer bundle..."
BUNDLE_DIR="$WORK_DIR/bundle"
mkdir -p "$BUNDLE_DIR/majestic-libs" "$BUNDLE_DIR/sensor" "$BUNDLE_DIR/sensors"
cp "$MAJESTIC_PATCHED"          "$BUNDLE_DIR/majestic"
cp "$LIBDIR"/*                  "$BUNDLE_DIR/majestic-libs/"
cp "$SENSORDIR"/*               "$BUNDLE_DIR/sensor/"
cp "$SENSORDIR"/*               "$BUNDLE_DIR/sensors/"
cp "$WORK_DIR/majestic.yaml"    "$BUNDLE_DIR/majestic.yaml"
cp -r "$WWWDIR"                 "$BUNDLE_DIR/www"
cp "$HASERL_SRC"                "$BUNDLE_DIR/haserl"

BUNDLE="$WORK_DIR/majestic-bundle.tar"
tar -C "$BUNDLE_DIR" --no-xattrs -cf "$BUNDLE" .
BUNDLE_SIZE=$(du -sh "$BUNDLE" | cut -f1)
ok "Bundle: $BUNDLE_SIZE"

# ── step 8: transfer to camera ────────────────────────────────────────────────

log "Transferring bundle to camera /tmp (via SSH pipe)..."
# No sftp on this camera — pipe through stdin
cat "$BUNDLE" | ssh -o ConnectTimeout=10 "$CAMERA" 'cat > /tmp/majestic-bundle.tar'
ok "Transfer complete"

# ── step 9: install on camera ─────────────────────────────────────────────────

log "Installing on camera (mode=$MODE)..."
camsh "
set -e
cd /tmp
tar xf majestic-bundle.tar
chmod +x /tmp/majestic /tmp/haserl
cp /tmp/haserl /usr/bin/haserl
mkdir -p /tmp/www
echo 'Bundle extracted'
"

if [[ "$MODE" == "permanent" ]]; then
    log "Copying files to /opt/majestic-install..."
    camsh "
set -e
mkdir -p /opt/majestic-install/libs /opt/majestic-install/sensor /opt/majestic-install/sensors
cp /tmp/majestic               /opt/majestic-install/majestic
cp /tmp/majestic-libs/*        /opt/majestic-install/libs/
cp /tmp/sensor/*               /opt/majestic-install/sensor/
cp /tmp/sensors/*              /opt/majestic-install/sensors/ 2>/dev/null || true
cp /tmp/majestic.yaml          /opt/majestic-install/majestic.yaml
cp -r /tmp/www                 /opt/majestic-install/www
cp /tmp/haserl                 /usr/bin/haserl
chmod +x /usr/bin/haserl
# Web UI (p/common.cgi) calls get_config() which returns /etc/majestic.yaml.
# Symlink that to /tmp/majestic.yaml so saves go through to /opt (via the
# /tmp/majestic.yaml -> /opt/majestic-install/majestic.yaml symlink).
ln -sf /tmp/majestic.yaml /etc/majestic.yaml
echo 'Copied to /opt/majestic-install, haserl to /usr/bin, /etc/majestic.yaml symlinked'
df -h /opt
"
    ok "Files installed to /opt/majestic-install"

    # ── step 9b: write init script ────────────────────────────────────────────
    log "Writing /etc/init.d/S95majestic..."
    camsh "
cat > /etc/init.d/S95majestic << 'INITEOF'
#!/bin/sh
# S95majestic — start OpenIPC majestic streamer instead of prudynt
# Installed by deploy-majestic.sh --mode permanent

MAJESTIC=/opt/majestic-install/majestic
MAJESTIC_LOG=/tmp/majestic.log
LD_PATH=/opt/majestic-install/libs:/lib:/usr/lib

[ -x \"\$MAJESTIC\" ] || exit 0

setup_tmp() {
    # majestic binary is patched to look for config/sensors/www in /tmp/
    mkdir -p /tmp/sensor /tmp/sensors /tmp/www
    # symlink config so web UI saves persist across reboots
    ln -sf /opt/majestic-install/majestic.yaml /tmp/majestic.yaml
    cp /opt/majestic-install/sensor/* /tmp/sensor/ 2>/dev/null || true
    cp /opt/majestic-install/sensors/* /tmp/sensors/ 2>/dev/null || true
    cp -r /opt/majestic-install/www/. /tmp/www/ 2>/dev/null || true
}

start() {
    # Kill prudynt — let it exit cleanly so ISP hardware is properly released
    if pidof prudynt > /dev/null 2>&1; then
        kill \$(pidof prudynt)
        sleep 2
    fi
    setup_tmp
    export LD_LIBRARY_PATH=\"\$LD_PATH\"
    nohup \"\$MAJESTIC\" > \"\$MAJESTIC_LOG\" 2>&1 &
    echo \"majestic started (pid \$!)\"
}

stop() {
    if pidof majestic > /dev/null 2>&1; then
        kill \$(pidof majestic)
        echo 'majestic stopped'
    fi
}

case \"\$1\" in
    start)  start ;;
    stop)   stop ;;
    restart) stop; sleep 1; start ;;
    *) echo \"Usage: \$0 {start|stop|restart}\"; exit 1 ;;
esac
INITEOF
chmod +x /etc/init.d/S95majestic
echo 'Init script written'
"
    ok "/etc/init.d/S95majestic written"
fi

ok "Camera setup complete"

# ── step 10: stop prudynt ─────────────────────────────────────────────────────
#
# Kill prudynt with SIGTERM so it can call IMP_ISP_Close() and release the ISP
# hardware cleanly. Do NOT rmmod/insmod tx-isp-t31 — that causes the module to
# enter an unrecoverable "Unloading" state. The already-loaded modules work fine
# once prudynt has released the ISP.

log "Stopping prudynt and any running majestic..."
camsh "
pidof majestic > /dev/null 2>&1 && kill \$(pidof majestic) && sleep 1 || true
if pidof prudynt > /dev/null 2>&1; then
    kill \$(pidof prudynt)
    sleep 2
fi
echo 'stopped'
"
ok "Stopped"

# ── step 11: start majestic ───────────────────────────────────────────────────

log "Starting majestic..."
if [[ "$MODE" == "permanent" ]]; then
    camsh "
mkdir -p /tmp/sensor /tmp/sensors /tmp/www
ln -sf /opt/majestic-install/majestic.yaml /tmp/majestic.yaml
cp /opt/majestic-install/sensor/* /tmp/sensor/ 2>/dev/null || true
cp /opt/majestic-install/sensors/* /tmp/sensors/ 2>/dev/null || true
cp -r /opt/majestic-install/www/. /tmp/www/ 2>/dev/null || true
export LD_LIBRARY_PATH=/opt/majestic-install/libs:/lib:/usr/lib
nohup /opt/majestic-install/majestic > /tmp/majestic.log 2>&1 &
sleep 4
if pidof majestic > /dev/null 2>&1; then
    echo 'majestic is running'
else
    echo 'majestic FAILED TO START'
    cat /tmp/majestic.log
    exit 1
fi
"
else
    camsh "
export LD_LIBRARY_PATH=/tmp/majestic-libs:/lib:/usr/lib
nohup /tmp/majestic > /tmp/majestic.log 2>&1 &
sleep 4
if pidof majestic > /dev/null 2>&1; then
    echo 'majestic is running'
else
    echo 'majestic FAILED TO START'
    cat /tmp/majestic.log
    exit 1
fi
"
fi
ok "majestic started"

# ── step 12: verify ──────────────────────────────────────────────────────────

log "Verifying startup..."
sleep 2

# Extract just the host from CAMERA (strip user@ prefix)
CAM_HOST="${CAMERA#*@}"

if curl -s --max-time 5 "http://$CAM_HOST:8081/metrics" | grep -q 'node_uname_info'; then
    ok "HTTP metrics endpoint reachable"
else
    warn "HTTP metrics not reachable — majestic may still be initializing"
fi

echo ""
echo "═══════════════════════════════════════════════════════════"
echo " Majestic is running on $CAM_HOST"
echo ""
echo " RTSP (use TCP transport — UDP is dropped on WiFi):"
echo "   ffplay -rtsp_transport tcp rtsp://<user>:<pass>@$CAM_HOST:554/ch0"
echo ""
echo " HTTP (auth = Linux root password):"
echo "   curl http://<user>:<pass>@$CAM_HOST:8081/image.jpg > snap.jpg"
echo "   curl http://$CAM_HOST:8081/metrics"
echo ""
echo " Logs: ssh $CAMERA 'tail -f /tmp/majestic.log'"
echo ""
if [[ "$MODE" == "permanent" ]]; then
    echo " Installed to /opt/majestic-install — survives reboot."
    echo " Init script: /etc/init.d/S95majestic"
    echo " To restore prudynt: rm /etc/init.d/S95majestic && reboot"
else
    echo " To restore prudynt: ssh $CAMERA 'kill \$(pidof majestic); prudynt &'"
    echo ""
    echo " NOTE: majestic runs from /tmp and will not survive a reboot."
    echo "       Run this script again after reboot, or use --mode permanent."
fi
echo "═══════════════════════════════════════════════════════════"
