# Wyze Cam V3 — OpenIPC Install Howto

Full walkthrough for installing OpenIPC on a Wyze Cam V3 (Ingenic T31X / GC2053 / RTL8189FTV)
from scratch, including WiFi, majestic streaming, IRCut, and IR LED day/night control.

**End state:** Camera boots autonomously, connects to WiFi via DHCP, streams H.264 at 1080p
via majestic, and switches between day/night modes with IR LED and IRCut control.

---

## Hardware

| Component | Details |
|---|---|
| SoC | Ingenic T31X |
| Sensor | GC2053 (2MP / 1080p) |
| WiFi | Realtek RTL8189FTV (SDIO) |
| NOR Flash | GigaDevice GD25Q128C — 16MB |

---

## Prerequisites

### Tools

- **CH341A USB SPI programmer** (the black "MiniProgrammer" style)
- **SOIC8 test clip** with PCB adapter for CH341A
- **`flashrom`** — `brew install flashrom` on macOS
- **`sshpass`** — `brew install sshpass`
- **Python 3** (for the majestic patcher)
- USB-UART adapter at 115200 baud (optional but useful for debugging)

### CH341A setup notes

- Verify voltage is **3.3V**, not 5V. Measure VCC on pin 8 of the 25 SPI (2×4) header with a multimeter — should read ~3.3V.
- SOIC8 clip: **red wire / pin 1 aligns with the dot** on the flash chip.
- Camera must be **powered OFF** whenever the clip is connected to a live programmer.

### Flash chip pinout on the Wyze V3 PCB

The GD25Q128C sits near the SoC. With the two rows of the SOIC8 chip oriented horizontally:
- Pin 1 (dot marker) is one of the corners.
- Use a multimeter in DC voltage mode (black on GND, red probe each pin) to find 3.3V — that's VCC (pin 8). Pin 1 is diagonally opposite.

---

## Step 1 — Back up the flash (optional but recommended)

With camera powered OFF and SOIC8 clip attached:

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -r backup.bin
# Verify with a second read:
flashrom -p ch341a_spi -c "GD25Q128C" -r backup2.bin
md5 backup.bin backup2.bin   # must match
```

If you have a bricked camera the flash may read as all `0xFF` — that's expected.

---

## Step 2 — Assemble the OpenIPC flash image

Download the **T31 NOR ultimate** bundle from the OpenIPC firmware releases:

```
https://github.com/OpenIPC/firmware/releases
File: openipc.t31-nor-ultimate.tgz
```

Extract it — you'll get `uImage.t31` and `rootfs.squashfs.t31`.

Also download the T31X NOR U-Boot:

```
https://github.com/OpenIPC/firmware/releases
File: u-boot-t31x-nor.bin
```

Assemble a 16MB image:

```bash
# Start with blank 16MB image
dd if=/dev/zero bs=1024 count=16384 | tr '\000' '\377' > openipc-t31x-16mb.bin

# U-Boot at offset 0x0 (256KB slot)
dd if=u-boot-t31x-nor.bin of=openipc-t31x-16mb.bin bs=1 seek=0 conv=notrunc

# Kernel at offset 0x50000 (2MB slot)
dd if=uImage.t31 of=openipc-t31x-16mb.bin bs=1 seek=$((0x50000)) conv=notrunc

# Rootfs at offset 0x250000 (8MB slot)
dd if=rootfs.squashfs.t31 of=openipc-t31x-16mb.bin bs=1 seek=$((0x250000)) conv=notrunc
```

Flash layout for reference:

| Partition | MTD | Offset | Size |
|---|---|---|---|
| boot (U-Boot) | mtd0 | 0x000000 | 256KB |
| env | mtd1 | 0x040000 | 64KB |
| kernel | mtd2 | 0x050000 | 2MB |
| rootfs | mtd3 | 0x250000 | 8MB |
| rootfs_data | mtd4 | 0xA50000 | rest |

---

## Step 3 — Flash OpenIPC

With camera powered OFF, SOIC8 clip on the flash chip, CH341A plugged into USB:

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -w openipc-t31x-16mb.bin
```

Wait for `VERIFIED` at the end. Then:

1. Remove the SOIC8 clip from the chip.
2. Unplug the CH341A from USB.
3. Power on the camera.

> **Important:** If the programmer is still connected (even just the USB cable) when the camera
> powers on, the SPI bus is held and the T31X cannot read the flash. Remove everything first.

The camera should boot into OpenIPC. Default SSH: `root@<camera-ip>`, password `12345`.

---

## Step 4 — Configure WiFi

WiFi uses U-Boot environment variables read at boot. Set them over SSH once the camera
is on a wired network (or connect UART and catch U-Boot prompt):

```bash
# From SSH (after first boot on wired network, or configure via U-Boot prompt)
fw_setenv wlandev rtl8189ftv-t31-wyze-v3
fw_setenv wlanssid "Your Network SSID"
fw_setenv wlanpass "your-wifi-password"
```

### How it works

The Wyze V3 RTL8189FTV is on the SDIO bus. The T31X OpenIPC kernel has `jzmmc` built in
(not a module), so SDIO is scanned at kernel init before any GPIOs are set — the WiFi chip
won't be detected unless SDIO is re-triggered after GPIO setup.

OpenIPC handles this automatically via `/etc/wireless/sdio` when `wlandev` is set to
`rtl8189ftv-t31-wyze-v3`. That entry does:

1. GPIO 57 → HIGH (powers the WiFi chip)
2. Writes `"INSERT"` to `/sys/devices/platform/jzmmc_v1.2.1/present` (triggers SDIO rescan)
3. `modprobe 8189fs rtw_power_mgnt=0 rtw_enusbss=0`

Then `/etc/network/interfaces.d/wlan0` runs `wpa_supplicant` with credentials pulled from
the U-Boot env via `fw_printenv`.

After setting the env vars, reboot and the camera should get a DHCP address on wlan0.

### WPA3 transition mode APs

The 8189fs driver supports WPA2-PSK only. If your AP advertises SAE+PSK (WPA3 transition
mode), it will still connect using WPA2-PSK. You may see `FT: Invalid key management type`
warnings in wpa_supplicant — these are harmless.

---

## Step 5 — Patch majestic (fix pink image)

majestic auto-detects the sensor via `sinfo`, which returns `gc2053_i2c` (with `_i2c`
suffix). It then looks for a sensor config file named `gc2053_i2c-t31.bin`, which doesn't
exist. The result is a pink/incorrect image.

**Fix:** Binary-patch the majestic binary to strip the `_i2c` suffix.

The `patch_majestic.py` script in `majestic-thingino-patch/` does this (among other patches
for the Thingino use case). On a pure OpenIPC install, only the `%s_%s` patch is needed:

```python
# Pattern: b'%s_%s\x00'  →  b'%s\x00\x00\x00\x00'
# Same length, just removes the _<suffix> from sensor name construction
```

### Applying the patch

```bash
# Download majestic from the camera
sshpass -p '12345' ssh root@<camera-ip> "cat /usr/bin/majestic" > majestic.orig

# Patch it (use patch_majestic.py or apply manually in Python)
python3 majestic-thingino-patch/patch_majestic.py majestic.orig majestic.patched

# Upload back
cat majestic.patched | sshpass -p '12345' ssh root@<camera-ip> \
    "cat > /usr/bin/majestic && chmod 755 /usr/bin/majestic"

# Restart majestic
sshpass -p '12345' ssh root@<camera-ip> "/etc/init.d/S95majestic restart"
```

> **Note:** The camera has no sftp-server, so `scp` won't work. Use `cat` piped over SSH.

The `patch_majestic.py` script verifies against the known-good binary MD5
(`d1cf8a3a450537f6df2e386c63c5fda2`) and will warn if the binary has changed.

---

## Step 6 — Configure majestic

Edit `/etc/majestic.yaml` on the camera. Key settings:

```yaml
system:
  webPort: 80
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
  irCutPin1: 53     # night (filter OUT — IR passes through)
  irCutPin2: 52     # day  (filter IN  — blocks IR)
  irCutSingleInvert: false
  lightMonitor: false   # disabled — we use ir-led-daemon instead
```

The IRCut filter is an H-bridge motor on GPIOs 52 and 53. majestic drives pin1 HIGH to
engage night mode (filter out), pin2 HIGH for day mode (filter in). The `night/on` and
`night/off` HTTP endpoints trigger this.

Access the stream:
- RTSP: `rtsp://root:12345@<camera-ip>/stream=0`
- JPEG snapshot: `http://root:12345@<camera-ip>/image.jpg`
- Metrics: `http://root:12345@<camera-ip>/metrics`

---

## Step 7 — IR LED daemon

majestic's built-in `lightMonitor` is unreliable on this camera (no dedicated light sensor
GPIO). Instead, a shell daemon polls `isp_tgain` from majestic's `/metrics` endpoint and
drives IRCut + IR LEDs based on thresholds.

Write `/usr/bin/ir-led-daemon.sh`:

```sh
#!/bin/sh
# tgain-based light monitor + IR LED control for Wyze Cam V3 on OpenIPC
TGAIN_NIGHT=2000
TGAIN_DAY=500
IR_PINS='47 49'
PID_FILE=/tmp/ir-led-daemon.pid

echo $$ > "$PID_FILE"

for pin in $IR_PINS; do
    echo "$pin" > /sys/class/gpio/export 2>/dev/null || true
    echo out > /sys/class/gpio/gpio${pin}/direction 2>/dev/null || true
done

set_leds() {
    for pin in $IR_PINS; do echo "$1" > /sys/class/gpio/gpio${pin}/value; done
}

go_night() { curl -s --max-time 2 http://localhost/night/on  > /dev/null; set_leds 1; echo "$(date): night (tgain=$1)"; }
go_day()   { curl -s --max-time 2 http://localhost/night/off > /dev/null; set_leds 0; echo "$(date): day   (tgain=$1)"; }

set_leds 0
mode=""

while true; do
    tgain=$(curl -s --max-time 2 http://localhost/metrics 2>/dev/null \
        | awk '/^isp_tgain /{print int($2)}')
    [ -z "$tgain" ] && sleep 5 && continue
    [ "$mode" != "night" ] && [ "$tgain" -gt "$TGAIN_NIGHT" ] && go_night "$tgain" && mode=night
    [ "$mode" != "day"   ] && [ "$tgain" -lt "$TGAIN_DAY"   ] && go_day   "$tgain" && mode=day
    sleep 5
done
```

```bash
chmod 755 /usr/bin/ir-led-daemon.sh
```

IR LED GPIO mapping:
- GPIO 47 — 850nm IR LED (active HIGH)
- GPIO 49 — 940nm IR LED (active HIGH)

### Threshold tuning

`isp_tgain` is ISP total gain. In a dark room it rises to 2000+; in daylight it drops
below 500. Adjust thresholds if transitions happen at wrong ambient levels.

---

## Step 8 — Wire ir-led-daemon into S95majestic

Edit `/etc/init.d/S95majestic` to start and stop the daemon alongside majestic:

```sh
#!/bin/sh
DAEMON="majestic"
PIDFILE="/var/run/$DAEMON.pid"
DAEMON_ARGS="-s"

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
    rm -f /tmp/ir-led-daemon.pid
    sleep 3
    rm -f /dev/shm/sub_mem_lock
}

case "$1" in
    start|stop) $1 ;;
    restart) stop; sleep 1; start ;;
    reload)  killall -1 "$DAEMON" ;;
    *) echo "Usage: $0 {start|stop|restart|reload}"; exit 1 ;;
esac
```

> **Persistence:** All files written to the camera (`/etc/`, `/usr/bin/`) persist across
> reboots via the JFFS2 overlay on mtd4 (rootfs_data). The OpenIPC overlayfs mounts this
> automatically.

---

## Verification

After a cold power cycle, the camera should:

1. Boot into OpenIPC (takes ~30s)
2. Connect to WiFi and obtain a DHCP address on wlan0
3. Start majestic automatically via S95majestic
4. Start ir-led-daemon (logged to `/tmp/ir-led-daemon.log`)

Quick check:

```bash
# Ping
ping -c 3 <camera-ip>

# SSH check
sshpass -p '12345' ssh root@<camera-ip> \
    "pidof majestic && echo majestic_ok; ip addr show wlan0 | grep inet"

# Grab a frame
curl -u root:12345 http://<camera-ip>/image.jpg -o test.jpg
```

The JPEG should show a real scene in color (not pink).

---

## USB Ethernet (optional)

The Wyze V3 USB port supports a Realtek RTL8152 USB 10/100 adapter via the `cdc_ether`
driver (the RTL8152 presents a CDC Ethernet interface). OpenIPC ships `cdc_ether` and
`usbnet` as loadable modules — they just aren't loaded by default.

**Step 1** — Add them to `/etc/modules`:

```
usbnet
cdc_ether
```

**Step 2** — Fix the stock `S40network` script. OpenIPC's default `set_wireless()` function
contains this line which hardcodes a static `192.168.2.10` address on eth0 instead of using
DHCP:

```sh
[ -e /sys/class/net/eth0 ] && ifconfig eth0 "${net:-192.168.2.10}" hw ether "${eth:-00:00:23:34:45:66}" up
```

Replace `/etc/init.d/S40network` with a version that calls `ifup eth0` instead:

```sh
#!/bin/sh
dev=$(fw_printenv -n wlandev)
mac=$(fw_printenv -n wlanmac)

set_wireless() {
    path=/etc/wireless
    if $path/usb "$dev" || $path/sdio "$dev"; then
        [ -n "$mac" ] && ip link set dev wlan0 address "$mac"
        ifup wlan0
    elif $path/modem "$dev"; then
        ifup usb0
        ifup eth1
    fi
    [ -e /sys/class/net/eth0 ] && ifup eth0
}

start() {
    echo "Starting network..."
    ifup lo
    if [ -n "$dev" ]; then
        set_wireless
    else
        ifup eth0
    fi
}

stop() {
    echo "Stopping network..."
    ifdown lo
    ifdown -f wlan0
    ifdown -f usb0
    ifdown -f eth1
    ifdown -f eth0
}

case "$1" in
    start|stop) $1 ;;
    restart|reload) stop; start ;;
    *) echo "Usage: $0 {start|stop|restart|reload}"; exit 1 ;;
esac
```

Also simplify `/etc/network/interfaces.d/eth0` — the stock version overrides the hardware
MAC with a U-Boot env var, which is unnecessary for a USB adapter:

```
iface eth0 inet dhcp
```

After a reboot, `eth0` will come up via DHCP with its real hardware MAC address.

---

## Hostname

The hostname is set from `/etc/hostname` at boot (via `/etc/inittab`). The stock value is
`openipc-t31`. To change it:

```bash
echo 'your-camera-name' > /etc/hostname
hostname your-camera-name
```

You can also set it in U-Boot env for reference (used by some DHCP clients):

```bash
fw_setenv hostname your-camera-name
```

The change persists via the JFFS2 overlay.

---

## SSH key authentication

Install your public key to avoid password prompts:

```bash
mkdir -p /root/.ssh
echo 'ssh-ed25519 AAAA... your@email' >> /root/.ssh/authorized_keys
chmod 700 /root/.ssh
chmod 600 /root/.ssh/authorized_keys
```

---

## Known limitations

- **UART BootROM injection:** Unlike Goke-based cameras, the T31X has **no UART bootROM
  injection protocol**. If you brick the camera, the only recovery paths are SD card boot
  (with SD power rail workaround) or CH341A direct flash write. Keep your flash backups.
