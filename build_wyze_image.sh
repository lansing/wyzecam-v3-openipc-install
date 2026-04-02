#!/bin/bash
set -euo pipefail

# ── Arguments ────────────────────────────────────────────────────────────────
WLAN_SSID=""
WLAN_PASS=""
USB_ETH="cdc"     # cdc | none  (r8152 not in stock T31X kernel 3.10.14)

usage() {
    echo "Usage: $0 [--ssid SSID] [--password PASS] [--usb-eth cdc|none]"
    echo "  --ssid / --password  Bake WiFi credentials into the image (optional)"
    echo "  --usb-eth            USB Ethernet driver to include (default: cdc)"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ssid)     WLAN_SSID="$2"; shift 2 ;;
        --password) WLAN_PASS="$2"; shift 2 ;;
        --usb-eth)  USB_ETH="$2";  shift 2 ;;
        --help)     usage ;;
        *)          echo "Unknown arg: $1"; usage ;;
    esac
done

if [ -n "$WLAN_SSID" ] && [ -z "$WLAN_PASS" ]; then
    echo "Error: --password required when --ssid is given"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ── Config ────────────────────────────────────────────────────────────────────
BUNDLE_URL="https://github.com/OpenIPC/firmware/releases/latest/download/openipc.t31-nor-ultimate.tgz"
BUNDLE_FILE="$SCRIPT_DIR/openipc.t31-nor-ultimate.tgz"
UBOOT_BIN="$SCRIPT_DIR/recovery/u-boot-t31x-nor.bin"
HOSTAPD_BIN="$SCRIPT_DIR/hostapd.bin"
WORK="$SCRIPT_DIR/build"

mkdir -p "$WORK"

# ── Download bundle if needed ─────────────────────────────────────────────────
if [ ! -f "$BUNDLE_FILE" ]; then
    echo "=== Downloading OpenIPC T31 NOR ultimate bundle ==="
    curl -L -o "$BUNDLE_FILE" "$BUNDLE_URL"
    if [ $? -ne 0 ] || [ ! -f "$BUNDLE_FILE" ]; then
        echo "ERROR: Failed to download bundle"
        exit 1
    fi
fi

# ── Extract bundle ────────────────────────────────────────────────────────────
echo "=== Extracting OpenIPC T31 NOR ultimate bundle ==="
tar xzf "$BUNDLE_FILE" -C "$WORK"
KERNEL_FILE="$WORK/uImage.t31"
ROOTFS_FILE="$WORK/rootfs.squashfs.t31"

[ -f "$KERNEL_FILE" ] || { echo "ERROR: uImage.t31 not found after extraction"; exit 1; }
[ -f "$ROOTFS_FILE" ] || { echo "ERROR: rootfs.squashfs.t31 not found after extraction"; exit 1; }

# ── Verify U-Boot binary ──────────────────────────────────────────────────────
if [ ! -f "$UBOOT_BIN" ]; then
    echo "ERROR: U-Boot binary not found at $UBOOT_BIN"
    echo "Download from OpenIPC releases or extract from recovery/"
    exit 1
fi
echo "  U-Boot: $(basename "$UBOOT_BIN") ($(wc -c < "$UBOOT_BIN") bytes)"

# ── Verify hostapd binary ─────────────────────────────────────────────────────
if [ ! -f "$HOSTAPD_BIN" ]; then
    echo "ERROR: hostapd.bin not found at $HOSTAPD_BIN"
    echo "Extract from a live camera: ssh root@<camera-ip> 'cat /usr/bin/hostapd' > hostapd.bin"
    exit 1
fi
HOSTAPD_MD5=$(md5sum "$HOSTAPD_BIN" | awk '{print $1}')
echo "  hostapd.bin: $HOSTAPD_MD5"
if [ "$HOSTAPD_MD5" != "5de51dfd5a6ed005751ac8a61e49f2d4" ]; then
    echo "  WARNING: hostapd.bin MD5 differs from known-good — proceeding anyway"
fi

# ── Unpack squashfs ───────────────────────────────────────────────────────────
echo "=== Unpacking rootfs ==="
WORK_ROOTFS="$WORK/rootfs-$$"
rm -rf "$WORK_ROOTFS" 2>/dev/null || true
unsquashfs -d "$WORK_ROOTFS" "$ROOTFS_FILE"
R="$WORK_ROOTFS"

# ── Patch majestic binary (sensor name fix only) ──────────────────────────────
echo "=== Patching majestic binary ==="
python3 - "$R/usr/bin/majestic" << 'PYEOF'
import sys, hashlib

src = sys.argv[1]
with open(src, 'rb') as f:
    data = f.read()

md5 = hashlib.md5(data).hexdigest()
KNOWN_MD5 = 'd1cf8a3a450537f6df2e386c63c5fda2'
if md5 != KNOWN_MD5:
    print(f'  WARNING: majestic MD5 {md5} != known {KNOWN_MD5} — patching anyway')
else:
    print(f'  majestic MD5 OK: {md5}')

# Only the sensor name fix: strips _i2c suffix from sensor name lookup
# gc2053_i2c -> gc2053 so majestic finds gc2053-t31.bin correctly
OLD = b'%s_%s\x00'
NEW = b'%s\x00\x00\x00\x00'
count = data.count(OLD)
if count == 0:
    print('  ERROR: sensor name pattern not found — majestic binary may have changed')
    sys.exit(1)
data = data.replace(OLD, NEW)
print(f'  [ok] %s_%s\\0 -> %s\\0 (removes _i2c suffix from sensor name, {count} occurrence(s))')

with open(src, 'wb') as f:
    f.write(data)
print(f'  Wrote patched majestic to {src}')
PYEOF
chmod 755 "$R/usr/bin/majestic"

# ── Install hostapd ───────────────────────────────────────────────────────────
echo "=== Installing hostapd ==="
cp "$HOSTAPD_BIN" "$R/usr/bin/hostapd"
chmod 755 "$R/usr/bin/hostapd"
echo "  hostapd installed to /usr/bin/hostapd"

# ── majestic.yaml ─────────────────────────────────────────────────────────────
echo "=== Writing majestic.yaml ==="
cat > "$R/etc/majestic.yaml" << 'YAML'
system:
  webPort: 80
  username: root
  password: 12345
video0:
  enabled: true
  codec: h264
  size: 1920x1080
  fps: 15
  bitrate: 2000
  rcMode: vbr
  gopSize: 1
video1:
  enabled: false
nightMode:
  colorToGray: true
  irCutPin1: 53
  irCutPin2: 52
  irCutSingleInvert: false
  lightMonitor: false
YAML

# ── ir-led-daemon ─────────────────────────────────────────────────────────────
echo "=== Writing ir-led-daemon.sh ==="
cat > "$R/usr/bin/ir-led-daemon.sh" << 'SH'
#!/bin/sh
TGAIN_NIGHT=2000
TGAIN_DAY=500
IR_PINS='47 49'
PID_FILE=/tmp/ir-led-daemon.pid
echo $$ > "$PID_FILE"
for pin in $IR_PINS; do
    echo "$pin" > /sys/class/gpio/export 2>/dev/null || true
    echo out > /sys/class/gpio/gpio${pin}/direction 2>/dev/null || true
done
set_leds() { for pin in $IR_PINS; do echo "$1" > /sys/class/gpio/gpio${pin}/value; done; }
go_night() { curl -s --max-time 2 http://localhost/night/on  >/dev/null; set_leds 1; echo "$(date): night (tgain=$1)"; }
go_day()   { curl -s --max-time 2 http://localhost/night/off >/dev/null; set_leds 0; echo "$(date): day   (tgain=$1)"; }
set_leds 0; mode=""
while true; do
    tgain=$(curl -s --max-time 2 http://localhost/metrics 2>/dev/null \
        | awk '/^isp_tgain /{print int($2)}')
    [ -z "$tgain" ] && sleep 5 && continue
    [ "$mode" != "night" ] && [ "$tgain" -gt "$TGAIN_NIGHT" ] && go_night "$tgain" && mode=night
    [ "$mode" != "day"   ] && [ "$tgain" -lt "$TGAIN_DAY"   ] && go_day   "$tgain" && mode=day
    sleep 5
done
SH
chmod 755 "$R/usr/bin/ir-led-daemon.sh"

# ── S95majestic ───────────────────────────────────────────────────────────────
echo "=== Writing S95majestic ==="
cat > "$R/etc/init.d/S95majestic" << 'SH'
#!/bin/sh
DAEMON="majestic"; PIDFILE="/var/run/$DAEMON.pid"; DAEMON_ARGS="-s"
start() {
    echo -n "Starting $DAEMON: "
    start-stop-daemon -b -m -S -q -p "$PIDFILE" -x "$DAEMON" -- $DAEMON_ARGS
    [ $? -eq 0 ] && echo "OK" || echo "FAIL"
    /usr/bin/ir-led-daemon.sh >> /tmp/ir-led-daemon.log 2>&1 &
}
stop() {
    echo -n "Stopping $DAEMON: "
    start-stop-daemon -K -q -p "$PIDFILE"
    [ $? -eq 0 ] && { rm -f "$PIDFILE"; echo "OK"; } || echo "FAIL"
    [ -f /tmp/ir-led-daemon.pid ] && kill $(cat /tmp/ir-led-daemon.pid) 2>/dev/null || true
    rm -f /tmp/ir-led-daemon.pid; sleep 3; rm -f /dev/shm/sub_mem_lock
}
case "$1" in
    start|stop) $1 ;;
    restart) stop; sleep 1; start ;;
    reload) killall -1 "$DAEMON" ;;
    *) echo "Usage: $0 {start|stop|restart|reload}"; exit 1 ;;
esac
SH
chmod 755 "$R/etc/init.d/S95majestic"

# ── S40network ────────────────────────────────────────────────────────────────
echo "=== Writing S40network ==="
cat > "$R/etc/init.d/S40network" << 'SH'
#!/bin/sh
dev=$(fw_printenv -n wlandev 2>/dev/null); mac=$(fw_printenv -n wlanmac 2>/dev/null)
set_wireless() {
    path=/etc/wireless
    if $path/usb "$dev" || $path/sdio "$dev"; then
        [ -n "$mac" ] && ip link set dev wlan0 address "$mac"; ifup wlan0
    elif $path/modem "$dev"; then ifup usb0; ifup eth1; fi
    [ -e /sys/class/net/eth0 ] && grep -q 1 /sys/class/net/eth0/carrier && ifup eth0
}
start() { echo "Starting network..."; ifup lo; if [ -n "$dev" ]; then set_wireless; else ifup eth0; fi; }
stop()  { echo "Stopping network..."; ifdown lo; ifdown -f wlan0; ifdown -f usb0; ifdown -f eth1; ifdown -f eth0; }
case "$1" in start|stop) $1 ;; restart|reload) stop; start ;; *) echo "Usage: $0 {start|stop|restart|reload}"; exit 1 ;; esac
SH
chmod 755 "$R/etc/init.d/S40network"

# ── eth0 interface ────────────────────────────────────────────────────────────
mkdir -p "$R/etc/network/interfaces.d"
echo "iface eth0 inet dhcp" > "$R/etc/network/interfaces.d/eth0"

# ── USB Ethernet modules ──────────────────────────────────────────────────────
echo "=== Configuring USB Ethernet (mode: $USB_ETH) ==="
sed -i '' '/^usbnet\|^cdc_ether\|^r8152/d' "$R/etc/modules" 2>/dev/null || true
case "$USB_ETH" in
    cdc)
        printf 'usbnet\ncdc_ether\n' >> "$R/etc/modules"
        echo "  Using cdc_ether (generic CDC — only option on T31X kernel 3.10.14)"
        ;;
    none)
        echo "  USB Ethernet modules omitted"
        ;;
    *)
        echo "ERROR: invalid --usb-eth value: $USB_ETH (use cdc or none)"; exit 1 ;;
esac

# ── rescue-ap.sh (uses udhcpd — confirmed present in ultimate bundle) ─────────
echo "=== Writing rescue-ap.sh ==="
cat > "$R/usr/bin/rescue-ap.sh" << 'SH'
#!/bin/sh
RESCUE_IP="172.19.0.1"
RESCUE_MASK="255.255.255.0"
RESCUE_DHCP_START="172.19.0.100"
RESCUE_DHCP_END="172.19.0.199"
LOG=/tmp/rescue.log
ACTIVE_FLAG=/tmp/rescue_ap_active

exec >> "$LOG" 2>&1

has_ip()   { ip addr show "$1" 2>/dev/null | grep -q 'inet '; }
has_link() { ip link show "$1" 2>/dev/null | grep -q 'state UP'; }

# Wait up to 60s for wlan0 or eth0 to get an IP
i=0
while [ $i -lt 60 ]; do
    has_ip wlan0 && { echo "$(date): wlan0 got IP — no rescue needed"; exit 0; }
    has_ip eth0  && { echo "$(date): eth0  got IP — no rescue needed"; exit 0; }
    sleep 5; i=$((i+5))
done

# eth0 has link but DHCP slow? Give it extra time.
if has_link eth0 && ! has_ip eth0; then
    echo "$(date): eth0 has link but no IP — waiting 20s more"
    sleep 20
    has_ip eth0 && { echo "$(date): eth0 got IP late — no rescue needed"; exit 0; }
fi

echo "$(date): No network after 80s — starting rescue AP"

# Switch wlan0 to AP mode
killall wpa_supplicant 2>/dev/null; sleep 1
ip addr flush dev wlan0 2>/dev/null
ip link set wlan0 down
iwconfig wlan0 mode Managed 2>/dev/null
ip link set wlan0 up

# Build SSID from last 3 MAC octets
WLAN_MAC=$(cat /sys/class/net/wlan0/address 2>/dev/null)
SUFFIX=$(echo "$WLAN_MAC" | awk -F: '{print $4$5$6}')
SSID="wyze-rescue-${SUFFIX:-000000}"

# hostapd config
cat > /tmp/hostapd-rescue.conf << CONF
interface=wlan0
driver=nl80211
ssid=$SSID
channel=6
hw_mode=g
CONF

# udhcpd config
cat > /tmp/udhcpd-rescue.conf << CONF
start   $RESCUE_DHCP_START
end     $RESCUE_DHCP_END
interface wlan0
opt router  $RESCUE_IP
opt dns     $RESCUE_IP
opt subnet  $RESCUE_MASK
lease_file /tmp/udhcpd-rescue.leases
CONF
touch /tmp/udhcpd-rescue.leases

/usr/bin/hostapd /tmp/hostapd-rescue.conf >> "$LOG" 2>&1 &
sleep 5

ip addr add ${RESCUE_IP}/24 dev wlan0 2>/dev/null || true
ip link set wlan0 up

udhcpd /tmp/udhcpd-rescue.conf
touch "$ACTIVE_FLAG"
echo "$(date): Rescue AP up: SSID=$SSID  camera=$RESCUE_IP"
echo "$(date): Connect to '$SSID' then:  ssh root@$RESCUE_IP  (password: 12345)"
SH
chmod 755 "$R/usr/bin/rescue-ap.sh"

# ── S45rescue ─────────────────────────────────────────────────────────────────
echo "=== Writing S45rescue ==="
cat > "$R/etc/init.d/S45rescue" << 'SH'
#!/bin/sh
case "$1" in
    start)
        echo "Starting rescue AP watchdog..."
        /usr/bin/rescue-ap.sh &
        ;;
    stop)
        killall hostapd 2>/dev/null || true
        kill $(cat /tmp/udhcpd-rescue.pid 2>/dev/null) 2>/dev/null || true
        rm -f /tmp/rescue_ap_active /tmp/udhcpd-rescue.pid
        ;;
    status)
        if [ -f /tmp/rescue_ap_active ]; then
            echo "Rescue AP: ACTIVE"
            tail -5 /tmp/rescue.log
        else
            echo "Rescue AP: standby (normal network or still waiting)"
        fi
        ;;
    *) echo "Usage: $0 {start|stop|status}"; exit 1 ;;
esac
SH
chmod 755 "$R/etc/init.d/S45rescue"

# ── motd ─────────────────────────────────────────────────────────────────────
echo "=== Writing /etc/motd ==="
cat > "$R/etc/motd" << 'MOTD'
Wyze Cam V3 -- OpenIPC

WiFi credentials:
  fw_printenv wlanssid wlanpass      # show current
  fw_setenv wlanssid "SSID"          # change SSID
  fw_setenv wlanpass "password"      # change password
  reboot                             # apply

Network status:
  ip addr                            # show all interfaces
  S45rescue status                   # check rescue AP state
  cat /tmp/rescue.log                # rescue AP log (if triggered)

Streaming:
  rtsp://root:12345@<ip>/stream=0
  http://<ip>/image.jpg

MOTD

# ── S01firstboot ──────────────────────────────────────────────────────────────
echo "=== Writing S01firstboot ==="
cat > "$R/etc/init.d/S01firstboot" << FIRSTBOOT_SCRIPT
#!/bin/sh
DONE_FLAG=/etc/openipc/firstboot_done
LOG=/tmp/firstboot.log
[ -f "\$DONE_FLAG" ] && exit 0
mkdir -p /etc/openipc
exec >> "\$LOG" 2>&1
echo "[firstboot] \$(date): starting"

INJECT_SSID="__INJECT_SSID__"
INJECT_PASS="__INJECT_PASS__"
INJECTED="__INJECTED__"

current_dev=\$(fw_printenv -n wlandev 2>/dev/null)
if [ "\$current_dev" != "rtl8189ftv-t31-wyze-v3" ]; then
    fw_setenv wlandev rtl8189ftv-t31-wyze-v3
    echo "[firstboot] Set wlandev=rtl8189ftv-t31-wyze-v3"
fi

if [ "\$INJECTED" = "yes" ] && [ -n "\$INJECT_SSID" ]; then
    fw_setenv wlanssid "\$INJECT_SSID"
    fw_setenv wlanpass "\$INJECT_PASS"
    echo "[firstboot] Set WiFi from build-time injection: ssid=\$INJECT_SSID"
fi

touch "\$DONE_FLAG"
echo "[firstboot] Done."
FIRSTBOOT_SCRIPT
chmod 755 "$R/etc/init.d/S01firstboot"

# ── Inject WiFi credentials into firstboot ────────────────────────────────────
if [ -n "$WLAN_SSID" ]; then
    echo "=== Injecting WiFi credentials (ssid=$WLAN_SSID) ==="
    SSID_ESC=$(printf '%s\n' "$WLAN_SSID" | sed 's/[[\.*^$()+?{|]/\\&/g')
    PASS_ESC=$(printf '%s\n' "$WLAN_PASS" | sed 's/[[\.*^$()+?{|]/\\&/g')
    sed -i '' "s|__INJECT_SSID__|$SSID_ESC|g" "$R/etc/init.d/S01firstboot"
    sed -i '' "s|__INJECT_PASS__|$PASS_ESC|g" "$R/etc/init.d/S01firstboot"
    sed -i '' "s|__INJECTED__|yes|g" "$R/etc/init.d/S01firstboot"
fi

# ── Repack squashfs ───────────────────────────────────────────────────────────
echo "=== Repacking squashfs ==="
ROOTFS_OUT="$WORK/rootfs.squashfs.wyze"
rm -f "$ROOTFS_OUT"
mksquashfs "$R" "$ROOTFS_OUT" -comp xz -b 131072 -noappend

SIZE=$(wc -c < "$ROOTFS_OUT")
MAX=$((8 * 1024 * 1024))
if [ "$SIZE" -gt "$MAX" ]; then
    echo "ERROR: rootfs is ${SIZE} bytes — exceeds 8MB partition limit (${MAX} bytes)"
    exit 1
fi
echo "  rootfs size: ${SIZE} bytes (limit: ${MAX})"

# ── Copy output files ─────────────────────────────────────────────────────────
cp "$KERNEL_FILE"  "$SCRIPT_DIR/wyze-v3-openipc-kernel.bin"
cp "$ROOTFS_OUT"   "$SCRIPT_DIR/wyze-v3-openipc-rootfs.bin"

# ── Full flash image ──────────────────────────────────────────────────────────
echo "=== Assembling full 16MB flash image ==="
FULLFLASH="$SCRIPT_DIR/wyze-v3-openipc-fullflash.bin"
dd if=/dev/zero bs=1M count=16 2>/dev/null | LC_ALL=C tr '\000' '\377' > "$FULLFLASH"
dd if="$UBOOT_BIN"    of="$FULLFLASH" bs=1 seek=0              conv=notrunc 2>/dev/null
dd if="$KERNEL_FILE"  of="$FULLFLASH" bs=1 seek=$((0x50000))  conv=notrunc 2>/dev/null
dd if="$ROOTFS_OUT"   of="$FULLFLASH" bs=1 seek=$((0x250000)) conv=notrunc 2>/dev/null

# ── Write U-Boot env partition (full flash only) ──────────────────────────────
echo "=== Writing U-Boot env partition ==="
python3 - "$FULLFLASH" "$WLAN_SSID" "$WLAN_PASS" << 'PYEOF'
import sys, struct, binascii

fullflash, wlanssid, wlanpass = sys.argv[1], sys.argv[2], sys.argv[3]
size = 0x10000

env_pairs = {
    'bootcmd':  'sf probe 0; setenv setargs setenv bootargs ${bootargs}; run setargs; sf read ${baseaddr} ${kernaddr} ${kernsize}; bootm ${baseaddr}',
    'bootargs': 'console=ttyS1,115200 panic=10 root=/dev/mtdblock3 init=/init mtdparts=jz_sfc:256k(boot),64k(env),2048k(kernel),${rootmtd}(rootfs),-(rootfs_data) mem=${osmem} rmem=${rmem} ${extras}',
    'baseaddr': '0x80600000',
    'kernaddr': '0x50000',
    'kernsize': '0x200000',
    'rootaddr': '0x250000',
    'rootmtd':  '8192k',
    'osmem':    '64M',
    'rmem':     '64M@0x4000000',
    'extras':   'nogmac',
    'wlandev':  'rtl8189ftv-t31-wyze-v3',
    'soc':      't31',
}
if wlanssid:
    env_pairs['wlanssid'] = wlanssid
    env_pairs['wlanpass'] = wlanpass

data = b''.join(f"{k}={v}\x00".encode() for k, v in env_pairs.items())
data += b'\x00'
data = data.ljust(size - 4, b'\xff')
crc = binascii.crc32(data) & 0xffffffff
block = struct.pack('<I', crc) + data

with open(fullflash, 'r+b') as f:
    f.seek(0x40000)
    f.write(block)
print(f"  Wrote env partition at offset 0x40000 ({len(block)} bytes)")
PYEOF

# ── Validate fullflash size ───────────────────────────────────────────────────
FLASH_SIZE=$(wc -c < "$FULLFLASH")
EXPECTED=$((16 * 1024 * 1024))
if [ "$FLASH_SIZE" -ne "$EXPECTED" ]; then
    echo "ERROR: fullflash is ${FLASH_SIZE} bytes — expected ${EXPECTED} (16MB)"
    exit 1
fi
echo "  fullflash size: ${FLASH_SIZE} bytes (16MB OK)"

echo ""
echo "=== Build complete ==="
echo "  wyze-v3-openipc-fullflash.bin   — flash with CH341A (initial install)"
echo "  wyze-v3-openipc-kernel.bin      — for mtd_write sysupgrade"
echo "  wyze-v3-openipc-rootfs.bin      — for mtd_write sysupgrade"
if [ -n "$WLAN_SSID" ]; then
    echo "  WiFi: '$WLAN_SSID' baked in — camera will join on first boot"
else
    echo "  WiFi: not baked in — set via fw_setenv after install"
fi
