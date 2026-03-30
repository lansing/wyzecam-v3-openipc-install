# Wyze Cam V3 — WiFi Access Point Experiment Journal

## Goal
Configure the OpenIPC camera as a WiFi access point that **bridges** clients onto the
wired network (192.168.20.0/24) without NAT. Clients connect to the AP and get a
192.168.20.x address from the existing IOT VLAN DHCP server (192.168.20.1).

## Hardware / network
- AP camera: wyzecam-v3-7, wlan0=192.168.20.185, eth0=192.168.20.231
- Test client: wyzecam-v3-2.lan, wired eth0=192.168.20.230 (do NOT take down), unused wlan0
- IOT VLAN: 192.168.20.0/24, router/DHCP 192.168.20.1, no external routing

## UART fallback
`/dev/tty.usbserial-BG01OQ8C` @ 115200. Use if both network interfaces go down.

## Architecture
```
[WiFi client] --802.11-- [wlan0 AP] --br0-- [eth0] --eth-- [IOT switch] ---> IOT VLAN
```
br0 = Linux bridge combining wlan0 (in AP mode) and eth0.
br0 gets its own DHCP lease on the IOT VLAN.
WiFi clients get DHCP from the IOT router (their frames traverse the bridge L2).

## Key findings from recon (2026-03-28)

- **No hostapd** on camera. No package manager with internet access.
- **brctl** available (`/usr/sbin/brctl`)
- **8189fs driver** (RTL8189FTV, SDIO ID 024C:F179)
  - Creates two interfaces: wlan0 (primary) and wlan1 (virtual)
  - wlan1 **accepts** `iwconfig mode Master` — driver supports AP mode via WEXT
  - wlan1 **rejects** `iwconfig essid` — ESSID/channel can only be set on wlan0
  - Conclusion: must reconfigure wlan0 itself for AP (can't use wlan1 independently)
- **mipsel** (MIPS32 little-endian) — ELF class 1, data 1, machine 8
- Thingino camera (wyzecam-v3-1.lan) also has no hostapd

## Approach

### Phase 1: Open network with WEXT (no hostapd)
Try `iwconfig wlan0 mode Master` + ESSID + channel. The 8189fs driver may handle
association internally for open networks. Simpler, avoids needing hostapd binary.

### Phase 2: WPA2 with hostapd
If open network works but WPA2 is needed, obtain mipsel hostapd binary (cross-compile
or find in OpenIPC feeds) and configure with `driver=wext`.

### Rollback
All changes go into a script. To revert to client mode:
```sh
/etc/init.d/S40network stop
brctl delbr br0
killall hostapd 2>/dev/null
modprobe -r 8189fs
modprobe 8189fs rtw_power_mgnt=0 rtw_enusbss=0
# restore wlan0 client config
fw_setenv wlandev rtl8189ftv-t31-wyze-v3
/etc/init.d/S40network start
```

---

## Key discovery: eth0 (USB RTL8152) is unreliable for bulk transfer

`/sys/class/net/eth0/statistics/rx_errors` = **8940** after brief use.
All attempts to transfer files >50KB via SSH/SCP/nc to eth0 fail with "Operation timed out".
SSH interactive commands work, but any bulk data transfer triggers the timeout.
Root cause unclear — may be physical USB connection issue, or driver interaction with 8189fs.

**Consequence**: use wlan0 (WiFi client mode) for file transfer once wlan0 is restored.

## Recovery after network loss (2026-03-28)

Camera became completely unreachable after nc transfer attempt crashed eth0.
wlan0 in AP/Master mode (not connected to WiFi network).
eth0 link died.

**UART recovery**: connect to `/dev/tty.usbserial-BG01OQ8C` @ 115200, then:
```sh
killall hostapd 2>/dev/null
ip link set wlan0 down
iwconfig wlan0 mode Managed
/etc/wireless/sdio rtl8189ftv-t31-wyze-v3
ifup wlan0
```

## hostapd binary status (FINAL)

Built successfully via Docker (Alpine + musl.cc mipsel-linux-musl toolchain):
- Source: hostapd 2.10 official
- Config: `CONFIG_DRIVER_NL80211=y`, `CONFIG_LIBNL_TINY=y`, `CONFIG_TLS=internal`
- Static binary, 3.6MB uncompressed, 1.7MB gzipped
- Installed at `/usr/bin/hostapd` on camera (MD5: `5de51dfd5a6ed005751ac8a61e49f2d4`)
- Build notes: drivers.mak patched to pass LIBNL_INC for libnl-tiny; libnl-tiny msg.h
  patched to define `struct ucred` inline (musl libc doesn't expose it without _GNU_SOURCE)

### Key build insight: CONFIG_DRIVER_WEXT is for wpa_supplicant only
`CONFIG_DRIVER_WEXT=y` in hostapd's .config adds driver_wext.o to `DRV_WPA_OBJS` (client),
NOT `DRV_AP_OBJS`. The AP-capable drivers are nl80211 and hostap. For RTL8189FTV, nl80211
works because the 8189fs driver registers with cfg80211 (phy0 visible at
`/sys/class/net/wlan0/phy80211`).

### Key build insight: CONFIG_DRIVER_NL80211 requires libnl
drivers.mak only uses `LIBNL_INC` for libnl32 builds. For `CONFIG_LIBNL_TINY=y`, must
pass `-I$(LIBNL_INC)` separately via DRV_CFLAGS (patched in drivers.mak).

---

## Session 2 — 2026-03-29

### AP working: hostapd nl80211 + bridge

**Outcome**: AP is fully operational. SSID "The Adobe Extra" broadcasting on channel 6,
Mode:Master. Bridge br0 (wlan0 + eth0) obtained DHCP from router. Camera can ping gateway.

#### Complete working sequence (via UART):

```sh
# 1. Kill client mode
killall wpa_supplicant 2>/dev/null
ip link set wlan0 down
iwconfig wlan0 mode Managed
ip link set wlan0 up

# 2. Write hostapd config
cat > /tmp/hostapd.conf << 'CONF'
interface=wlan0
driver=nl80211
ssid=The Adobe Extra
channel=6
hw_mode=g
CONF

# 3. Start hostapd (open network)
hostapd -dd /tmp/hostapd.conf 2>&1 &

# 4. Create bridge (after hostapd is running)
brctl addbr br0
brctl addif br0 eth0
brctl addif br0 wlan0
brctl stp br0 off
ip link set br0 up
udhcpc -i br0 -t 10 -q
```

**Verified**:
- `iwconfig wlan0`: Mode:Master, ESSID:"The Adobe Extra", Freq:2.437 GHz
- `brctl show br0`: eth0 and wlan0 both listed as bridge ports
- `ip addr show br0`: got DHCP address from main LAN (192.168.1.140)
- `ping -I br0 192.168.1.1`: gateway reachable (0% packet loss)
- hostapd log: `wlan0: AP-ENABLED`, nl80211 detected bridge interface

**Note**: eth0 on this run connected to the main LAN (192.168.1.x), not the IOT VLAN
(192.168.20.x). The bridging architecture works correctly — WiFi clients joining "The Adobe
Extra" will get DHCP from whatever network eth0 is connected to.

#### Client association test: PASSED

Test client wyzecam-v3-2.lan wlan0 connected to the AP:

```sh
# On wyzecam-v3-2.lan
ip link set wlan0 up
iwconfig wlan0 essid 'The Adobe Extra'
udhcpc -i wlan0 -t 10 -q
```

Results:
- Associated to AP `4C:24:CE:2A:24:F5`, freq 2.437 GHz, 54 Mb/s
- DHCP lease: **192.168.1.110/24** from server 192.168.1.1 — no NAT, real routed address
- `ping -I wlan0 192.168.1.1`: **0% packet loss**, RTT ~2ms

Also verified with a laptop client — same result (DHCP from 192.168.1.x, gateway reachable).

**Core goal achieved**: WiFi clients bridge onto the wired network without NAT.

Note: eth0 on this run connected to main LAN (192.168.1.x). To bridge onto the IOT VLAN
(192.168.20.x), plug eth0 into the IOT switch — WiFi clients will then get 192.168.20.x
addresses from that router.

---

## Session 1 — 2026-03-28

### Step 1: Disable wlan0 client mode, configure as open AP

SSH via eth0 (192.168.20.231) — safe path that doesn't depend on wlan0.

```sh
# Kill wpa_supplicant and bring down wlan0 as client
killall wpa_supplicant
ifdown wlan0

# Set wlan0 to Master mode
iwconfig wlan0 mode Master
iwconfig wlan0 essid 'The Adobe Extra'
iwconfig wlan0 channel 6
ip link set wlan0 up
```

### Step 2: Bridge wlan0 + eth0

```sh
# Bring eth0 out of standalone mode
ifdown eth0

# Create bridge
brctl addbr br0
brctl addif br0 eth0
brctl addif br0 wlan0
brctl stp br0 off

# Bring up bridge and get DHCP
ip link set br0 up
udhcpc -i br0 -x hostname:wyzecam-v3-7
```

---
