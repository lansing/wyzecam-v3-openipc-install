# Wyze Cam V3 OpenIPC — WiFi Access Point + Bridge HOWTO

Configure an OpenIPC Wyze Cam V3 (Ingenic T31X + RTL8189FTV) as a WiFi access point
that **bridges** clients onto the wired network without NAT. WiFi clients associate with
the camera's AP and receive DHCP directly from the upstream router as if they were on a
wired port.

```
[WiFi client] --802.11-- [wlan0 AP] --br0-- [eth0] --eth-- [switch] ---> LAN/router
```

---

## Platform notes

- **SoC**: Ingenic T31X (MIPS32r1 little-endian, mipsel)
- **WiFi**: Realtek RTL8189FTV (`8189fs` kernel module)
  - Registers with cfg80211 (`/sys/class/net/wlan0/phy80211` present) → nl80211 works
  - `iwconfig wlan0 mode Master` sets AP mode at the WEXT level, but ESSID cannot be
    set via WEXT — **hostapd with `driver=nl80211` is required**
  - `CONFIG_DRIVER_WEXT=y` in hostapd's .config is client-only (wpa_supplicant); the
    AP-capable driver for this chip is `CONFIG_DRIVER_NL80211=y`
- **libc**: musl (via OpenIPC's uclibc-ng build, but the USB ethernet uses musl.cc
  cross-compiler for external builds)
- **USB Ethernet**: RTL8152 (`cdc_ether` + `usbnet` modules, autoloaded via `/etc/modules`)

---

## Operating without a serial connection

The setup can be done entirely over SSH once OpenIPC is installed and the camera has a
working network connection. The key rule:

> **Always SSH via eth0 (USB ethernet) when reconfiguring wlan0.**
> Never reconfigure wlan0 from a wlan0 SSH session — that connection will die mid-command.

### Why the bridge transition is safe over eth0 SSH

When switching from client to AP mode, eth0 gets enslaved to br0. Its standalone IP
disappears for a brief moment, then br0 acquires an IP via DHCP (typically <1 second on
a local network). Standard TCP keepalive/retransmit timers are 1–3 seconds for the first
retransmit, so an active SSH session via eth0 survives the transition uninterrupted in
normal conditions.

If you want zero risk of disconnection, use the **reboot approach**: configure all files
while in client mode (no wlan0 changes), then reboot. The startup script applies the new
mode cleanly at boot with no live SSH session at risk.

### SSH-safe workflow (no reboot required)

```
1. SSH to camera via eth0 IP
2. Edit /etc/wifi_mode.conf  (set MODE=ap or MODE=client)
3. Run: /etc/init.d/S45wifi_mode switch
4. SSH reconnects to the same IP (now on br0 instead of eth0)
```

### Reboot-safe workflow (zero risk)

```
1. SSH to camera (either interface)
2. Edit /etc/wifi_mode.conf
3. Reboot — startup script applies the new mode
```

---

## Part 1: Cross-compile hostapd for mipsel

Build on a Linux host or macOS with Docker. All steps run inside an Alpine 3.19 container.

### 1.1 Build libnl-tiny (static, mipsel-linux-musl)

hostapd's nl80211 driver requires libnl. libnl-tiny is a minimal implementation suitable
for embedded use. The full libnl3 also works if you prefer.

```bash
docker run --name hostapd-build alpine:3.19 sh -c '
set -e
apk add --no-cache build-base wget ca-certificates cmake

# Mipsel musl toolchain
wget -q https://musl.cc/mipsel-linux-musl-cross.tgz -O /tmp/tc.tgz
tar -xzf /tmp/tc.tgz -C /opt/
export PATH=/opt/mipsel-linux-musl-cross/bin:$PATH
CROSS=mipsel-linux-musl-

# libnl-tiny source
wget -q https://codeload.github.com/openwrt/libnl-tiny/tar.gz/refs/heads/master \
    -O /tmp/lt.tgz
tar -xzf /tmp/lt.tgz -C /tmp/

# CMake toolchain file for cross-compilation
cat > /tmp/mipsel-tc.cmake << EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_C_COMPILER /opt/mipsel-linux-musl-cross/bin/mipsel-linux-musl-gcc)
set(CMAKE_AR     /opt/mipsel-linux-musl-cross/bin/mipsel-linux-musl-ar     CACHE FILEPATH "")
set(CMAKE_RANLIB /opt/mipsel-linux-musl-cross/bin/mipsel-linux-musl-ranlib CACHE FILEPATH "")
EOF

mkdir /tmp/libnl-build && cd /tmp/libnl-build
cmake /tmp/libnl-tiny-master \
    -DCMAKE_TOOLCHAIN_FILE=/tmp/mipsel-tc.cmake \
    -DBUILD_SHARED_LIBS=OFF
make -j$(nproc)

# Install headers and static lib
mkdir -p /opt/sysroot/lib
cp libnl-tiny.a /opt/sysroot/
cp -r /tmp/libnl-tiny-master/include/. /opt/sysroot/include_nl/
echo "libnl-tiny built OK"
'
```

### 1.2 Build hostapd 2.10 (static, nl80211)

Two patches are needed:

1. **`src/drivers/drivers.mak`** — the upstream file only passes `LIBNL_INC` to the
   compiler when building against libnl3 (`CONFIG_LIBNL32`). For `CONFIG_LIBNL_TINY` the
   include path is silently dropped. Patch adds it.

2. **`include_nl/netlink/msg.h`** — musl libc does not expose `struct ucred` without
   `_GNU_SOURCE`. The header uses the struct directly. Patch defines it inline.

```bash
docker exec hostapd-build sh -c '
set -e
export PATH=/opt/mipsel-linux-musl-cross/bin:$PATH
CROSS=mipsel-linux-musl-

wget -q https://w1.fi/releases/hostapd-2.10.tar.gz -O /tmp/h.tgz
tar -xzf /tmp/h.tgz -C /tmp/
cd /tmp/hostapd-2.10

# Patch 1: pass LIBNL_INC to compiler when using libnl-tiny
sed -i "s/DRV_LIBS += -lnl-tiny/DRV_LIBS += -lnl-tiny\n  ifdef LIBNL_INC\n    DRV_CFLAGS += -I\$(LIBNL_INC)\n  endif/" \
    src/drivers/drivers.mak

# Patch 2: define struct ucred for musl libc
sed -i "1s|^|#include <sys/types.h>\n#ifndef __struct_ucred_defined\n#define __struct_ucred_defined\nstruct ucred { pid_t pid; uid_t uid; gid_t gid; };\n#endif\n|" \
    /opt/sysroot/include_nl/netlink/msg.h

# hostapd .config — nl80211 only, no RADIUS, internal TLS (no OpenSSL dependency)
cd hostapd
cat > .config << CONF
CONFIG_DRIVER_NL80211=y
CONFIG_LIBNL_TINY=y
CONFIG_IEEE8021X_EAPOL=y
CONFIG_NO_RADIUS=y
CONFIG_NO_ACCOUNTING=y
CONFIG_NO_VLAN=y
CONFIG_TLS=internal
CONFIG_INTERNAL_LIBTOMMATH=y
CONFIG_INTERNAL_LIBTOMMATH_FAST=y
CONF

make -j$(nproc) \
    CC="${CROSS}gcc" \
    LD="${CROSS}ld" \
    AR="${CROSS}ar" \
    LIBNL_INC=/opt/sysroot/include_nl \
    LDFLAGS="-static -static-libgcc -L/opt/sysroot"

echo "hostapd built: $(ls -lh hostapd)"
'
```

### 1.3 Extract the binary

```bash
docker cp hostapd-build:/tmp/hostapd-2.10/hostapd/hostapd ./hostapd-mipsel
docker rm hostapd-build

file hostapd-mipsel
# → ELF 32-bit LSB pie executable, MIPS, MIPS-I version 1 (SYSV), static-pie linked

md5sum hostapd-mipsel
gzip -k hostapd-mipsel          # produces hostapd-mipsel.gz (~1.7 MB)
```

Verify the nl80211 driver is compiled in:
```bash
strings hostapd-mipsel | grep wpa_driver_nl80211_ops
# → wpa_driver_nl80211_ops   (must appear)
```

---

## Part 2: Transfer to camera

The camera has no `sftp-server`, so use a raw SSH pipe. eth0 must be up and reachable;
fall back to UART base64 transfer if needed (see below).

```bash
# Via SSH (no sftp-server — use cat pipe)
ssh root@<camera-ip> 'cat > /tmp/hostapd.gz' < hostapd-mipsel.gz

# On camera: decompress and install
ssh root@<camera-ip> 'gunzip -c /tmp/hostapd.gz > /usr/bin/hostapd && chmod 755 /usr/bin/hostapd'

# Verify
ssh root@<camera-ip> 'md5sum /usr/bin/hostapd; hostapd -v 2>&1 | head -2'
```

### UART fallback transfer (no network)

If the camera is offline, transfer via UART using base64 chunks:

```bash
# On host — encode and send in 512-byte chunks
python3 - hostapd-mipsel.gz /tmp/hostapd.gz << 'EOF'
import serial, time, sys, base64, hashlib

UART = '/dev/tty.usbserial-BG01OQ8C'
ser  = serial.Serial(UART, 115200, timeout=0.1)

def prompt(timeout=15):
    buf = b''
    t = time.time() + timeout
    while time.time() < t:
        c = ser.read(ser.in_waiting or 1)
        if c:
            buf += c
            sys.stdout.buffer.write(c); sys.stdout.buffer.flush()
            if buf.decode('utf-8','replace').rstrip().endswith(('#','$')):
                time.sleep(0.05); buf += ser.read(ser.in_waiting)
                return
        else: time.sleep(0.02)

def cmd(s, t=15):
    ser.write((s+'\n').encode()); prompt(t)

data = open(sys.argv[1],'rb').read()
md5  = hashlib.md5(data).hexdigest()
dest = sys.argv[2]
ser.write(b'\n'); prompt(3)
cmd(f'rm -f {dest}')
for i,off in enumerate(range(0,len(data),512)):
    chunk = base64.b64encode(data[off:off+512]).decode()
    cmd(f'printf "%s" "{chunk}" | base64 -d >> {dest}')
    if (i+1)%20==0: print(f'{off+512}/{len(data)} bytes')
cmd(f'md5sum {dest}')
print('expected:', md5)
ser.close()
EOF
```

---

## Part 3: Install the startup script

The startup script manages both modes and persists across reboots. Install it once; after
that, changing `/etc/wifi_mode.conf` and rebooting (or running `switch`) is all that's
needed.

### 3.1 Transfer the files

```bash
# From the host — transfer via SSH cat pipe (camera has no sftp-server)
ssh root@<camera-ip> 'cat > /etc/wifi_mode.conf'  < wifi_mode.conf
ssh root@<camera-ip> 'cat > /etc/init.d/S45wifi_mode' < S45wifi_mode
ssh root@<camera-ip> 'chmod 755 /etc/init.d/S45wifi_mode'
```

### 3.2 Edit the config on the camera

`/etc/wifi_mode.conf`:
```sh
MODE=ap           # "ap" or "client"
AP_SSID=MyAP
AP_CHANNEL=6
AP_HW_MODE=g
AP_PASSPHRASE=    # empty = open network
AP_BRIDGE_IFACE=eth0
```

### 3.3 Apply immediately (no reboot)

```sh
# Safe to run over SSH via eth0 — reads config and transitions to the new mode
/etc/init.d/S45wifi_mode switch
```

### 3.4 Verify

```sh
/etc/init.d/S45wifi_mode status
```

Output in AP mode:
```
Config: MODE=ap
hostapd: running
  wlan0     IEEE 802.11bg  ESSID:"MyAP"
            Mode:Master  Frequency:2.437 GHz  Access Point: 4C:24:CE:2A:24:F5
bridge br0:
  br0  8000.3c18a0d60078  no  eth0
                               wlan0
  inet 192.168.1.140/24 ...
```

### 3.5 Switch back to client mode

```sh
# Edit config
sed -i 's/^MODE=.*/MODE=client/' /etc/wifi_mode.conf

# Apply
/etc/init.d/S45wifi_mode switch
```

---

## Part 4: Run the AP manually (without the startup script)

### 4.1 Stop wpa_supplicant and prepare wlan0

```sh
killall wpa_supplicant 2>/dev/null
ip link set wlan0 down
iwconfig wlan0 mode Managed    # reset to known state
ip link set wlan0 up
```

### 4.2 Write hostapd config

**Open network:**
```sh
cat > /tmp/hostapd.conf << 'CONF'
interface=wlan0
bridge=br0
driver=nl80211
ssid=MyAP
channel=6
hw_mode=g
CONF
```

**WPA2-PSK:**
```sh
cat > /tmp/hostapd.conf << 'CONF'
interface=wlan0
bridge=br0
driver=nl80211
ssid=MyAP
channel=6
hw_mode=g
wpa=2
wpa_passphrase=yourpassword
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
CONF
```

### 4.3 Start hostapd

```sh
# Background (quiet)
hostapd /tmp/hostapd.conf &

# Or with debug output to diagnose issues
hostapd -dd /tmp/hostapd.conf 2>&1 &
```

Verify it started:
```sh
iwconfig wlan0 | grep -E 'ESSID|Mode|Freq'
# → Mode:Master  Frequency:2.437 GHz  ESSID:"MyAP"
```

Key lines to look for in debug output:
```
nl80211: Setup AP(wlan0) - device_ap_sme=1
wlan0: AP-ENABLED
```

### 4.4 Create the bridge

Add both wlan0 (AP) and eth0 (wired uplink) to a single L2 bridge. Do this **after**
hostapd is running — hostapd detects the bridge via netlink. Note that `bridge=br0` in
the hostapd config tells hostapd to expect the bridge; create it manually here.

```sh
brctl addbr br0
brctl addif br0 eth0
brctl addif br0 wlan0
brctl stp br0 off          # no STP needed for a 2-port bridge
ip link set br0 up

# Get DHCP on the bridge (camera's management address)
udhcpc -i br0 -t 10 -q
```

Verify:
```sh
brctl show br0
# bridge name  bridge id       STP  interfaces
# br0          8000.xxxx       no   eth0
#                                   wlan0

ip addr show br0 | grep inet
# inet 192.168.1.140/24 ...  ← same subnet as eth0's network

ping -I br0 -c3 <gateway>
# 0% packet loss
```

---

## Part 5: Test client connectivity

From a WiFi client (phone, laptop, or another OpenIPC camera's wlan0):

```sh
# On test client (e.g. wyzecam-v3-2.lan wlan0)
ip link set wlan0 up
iwconfig wlan0 essid 'MyAP'     # open network
udhcpc -i wlan0 -t 10 -q

# Verify
iwconfig wlan0 | grep 'Access Point'
# → Access Point: 4C:24:CE:2A:24:F5   ← AP camera's MAC

ip addr show wlan0 | grep inet
# → inet 192.168.1.110/24   ← address from router, not camera

ping -I wlan0 -c3 <gateway>
# 0% packet loss — traffic flows: client → wlan0(AP) → br0 → eth0 → router
```

The client's DHCP address comes from the **upstream router** (same pool as wired clients).
The camera acts as a transparent L2 bridge — no NAT, no separate subnet.

---

## Part 6: Rollback to client mode

**Via the startup script (preferred):**
```sh
sed -i 's/^MODE=.*/MODE=client/' /etc/wifi_mode.conf
/etc/init.d/S45wifi_mode switch
```

**Manually:**
```sh
# Kill AP and bridge
killall hostapd 2>/dev/null
ip link set br0 down
brctl delif br0 wlan0 2>/dev/null
brctl delif br0 eth0 2>/dev/null
brctl delbr br0 2>/dev/null

# Restore wlan0 as client
ip link set wlan0 down
iwconfig wlan0 mode Managed
/etc/wireless/sdio rtl8189ftv-t31-wyze-v3   # reload driver config
ifup wlan0

# Restore eth0 as standalone with DHCP
udhcpc -i eth0 -t 10 -q
```

---

## Troubleshooting

### "No drivers enabled / Failed to initialize global context"

The hostapd binary has no AP driver compiled in. Check with:
```sh
strings /usr/bin/hostapd | grep wpa_driver_nl80211_ops
```
If nothing prints, rebuild with `CONFIG_DRIVER_NL80211=y`. Note: `CONFIG_DRIVER_WEXT=y`
is for wpa_supplicant (client) only — it does not add AP capability to hostapd.

### hostapd exits silently with `driver=wext`

Same root cause as above — the wext driver is not a valid AP driver for hostapd in
version 2.10. Use `driver=nl80211`.

### DHCP timeout after bridging

After adding wlan0 to the bridge, the camera's own ARP cache may be stale. Flush it:
```sh
ip route flush cache
ping -I br0 -c1 <gateway>
```

### wlan0 ESSID "SET failed: Operation not permitted"

The 8189fs driver rejects WEXT ESSID setting while in Master mode. This is expected —
ESSID configuration must go through hostapd, not iwconfig.

### USB ethernet brownout (rx_errors accumulating)

The RTL8152 USB adapter requires adequate power. If `/sys/class/net/eth0/statistics/rx_errors`
grows rapidly, the USB power rail is insufficient. Use a powered USB hub or a higher-rated
power supply for the camera.

---

## Reference: files to deploy

| Local file | Camera path | Purpose |
|---|---|---|
| `hostapd-mipsel.gz` | `/usr/bin/hostapd` | hostapd binary (decompress on camera) |
| `wifi_mode.conf` | `/etc/wifi_mode.conf` | Mode config (edit to taste) |
| `S45wifi_mode` | `/etc/init.d/S45wifi_mode` | Startup script (chmod 755) |

### Quick install from host

```bash
CAMERA=<camera-eth0-ip>

# hostapd binary
ssh root@$CAMERA 'cat > /tmp/hostapd.gz' < hostapd-mipsel.gz
ssh root@$CAMERA 'gunzip -c /tmp/hostapd.gz > /usr/bin/hostapd && chmod 755 /usr/bin/hostapd'

# mode config and init script
ssh root@$CAMERA 'cat > /etc/wifi_mode.conf'      < wifi_mode.conf
ssh root@$CAMERA 'cat > /etc/init.d/S45wifi_mode' < S45wifi_mode
ssh root@$CAMERA 'chmod 755 /etc/init.d/S45wifi_mode'

# activate immediately (no reboot needed)
ssh root@$CAMERA '/etc/init.d/S45wifi_mode switch'

# verify
ssh root@$CAMERA '/etc/init.d/S45wifi_mode status'
```
