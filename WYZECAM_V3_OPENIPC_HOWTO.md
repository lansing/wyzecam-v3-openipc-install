# Wyze Cam V3 — OpenIPC Install Howto

Walkthrough for installing OpenIPC on a Wyze Cam V3 (Ingenic T31X / GC2053 / RTL8189FTV).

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

- **CH341A USB SPI programmer** (the black "MiniProgrammer" style) — needed for Path A only
- **SOIC8 test clip** with PCB adapter for CH341A — needed for Path A only
- **`flashrom`** — `brew install flashrom` on macOS — needed for Path A only
- **`sshpass`** — `brew install sshpass`
- **Python 3** (for the build script)
- USB-UART adapter at 115200 baud (optional, useful for debugging)

### CH341A setup notes (Path A only)

- Verify voltage is **3.3V**, not 5V. Measure VCC on pin 8 of the 25 SPI (2×4) header with a multimeter.
- SOIC8 clip: **red wire / pin 1 aligns with the dot** on the flash chip.
- Camera must be **powered OFF** whenever the clip is connected to a live programmer.
- If the programmer is still connected (even just the USB cable) when the camera powers on,
  the SPI bus is held and the T31X cannot read the flash. Remove everything first.

---

## Building the Image

The `build_wyze_image.sh` script assembles a complete OpenIPC image customized for the
Wyze Cam V3. It handles everything: sensor patching, majestic config, IR LED daemon,
network setup, rescue AP, and first-boot WiFi credential injection.

### Requirements

- macOS (tested) or Linux
- Python 3
- `squashfs-tools` — `brew install squashfs` on macOS (provides `mksquashfs` and `unsquashfs`)
- Cached OpenIPC bundle (downloaded automatically on first run)

### Usage

```bash
# Build without WiFi credentials (set manually after install)
./build_wyze_image.sh

# Build with WiFi credentials baked in (recommended)
./build_wyze_image.sh --ssid "Your Network" --password "your-password"
```

### What the build produces

| File | Size | Purpose |
|---|---|---|
| `wyze-v3-openipc-fullflash.bin` | 16MB | Complete flash image — CH341A programmer (Path A) |
| `wyze-v3-openipc-kernel.bin` | ~1.7MB | Kernel partition — sysupgrade (Path B) |
| `wyze-v3-openipc-rootfs.bin` | ~7.8MB | Rootfs partition — sysupgrade (Path B) |

### What's baked into the image

1. **Majestic sensor patch** — strips `_i2c` suffix from sensor name so `gc2053` config is found (fixes pink image)
2. **majestic.yaml** — 1920x1080 H.264, IRCut pins 53/52, lightMonitor disabled
3. **ir-led-daemon.sh** — polls `isp_tgain` from `/metrics`, drives IRCut + IR LEDs (GPIO 47/49)
4. **S95majestic** — starts majestic + ir-led-daemon at boot
5. **S40network** — DHCP on both wlan0 and eth0 (no hardcoded static IP)
6. **eth0 interface config** — simple `iface eth0 inet dhcp`
7. **USB Ethernet modules** — `usbnet` and `cdc_ether` in `/etc/modules`
8. **rescue-ap.sh + S45rescue** — watchdog that starts a WiFi AP if no network after 80s
9. **S01firstboot** — sets `wlandev` and injects WiFi credentials into U-Boot env on first boot
10. **/etc/motd** — usage instructions displayed on SSH login

### Rescue AP behavior

If neither wlan0 nor eth0 gets an IP within ~80 seconds of boot, a rescue access point
starts automatically:
- SSID: `wyze-rescue-<last-3-mac-octets>` (open, no password)
- Camera IP: `172.19.0.1`
- DHCP range: `172.19.0.100`–`172.19.0.199`
- Connect to the AP, then `ssh root@172.19.0.1` (password: `12345`)
- Set WiFi credentials: `fw_setenv wlanssid "SSID"` / `fw_setenv wlanpass "pass"`
- Reboot

If ethernet has a working DHCP connection, the rescue AP never starts — even if WiFi fails.

---

## Installation Paths

Choose one based on your starting point.

### Path A — CH341A Flash Programmer

Use this for: **factory firmware**, **bricked cameras**, or **clean installs from scratch**.

This writes the complete 16MB image directly to the NOR flash chip, replacing everything
including U-Boot.

#### Step 1 — Back up the flash (recommended)

With camera powered OFF and SOIC8 clip attached:

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -r backup.bin
# Verify with a second read:
flashrom -p ch341a_spi -c "GD25Q128C" -r backup2.bin
md5 backup.bin backup2.bin   # must match
```

If the flash reads as all `0xFF`, the chip was already erased — that's expected on a bricked camera.

#### Step 2 — Write the image

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -w wyze-v3-openipc-fullflash.bin
```

Wait for `VERIFIED` at the end.

#### Step 3 — Power on

1. Remove the SOIC8 clip from the chip.
2. Unplug the CH341A from USB.
3. Power on the camera.

The camera should boot into OpenIPC within ~30 seconds.

#### Step 4 — Connect

If you built with `--ssid`/`--password`, the camera will join your WiFi automatically.
Find its IP via your router's DHCP table or scan:

```bash
nmap -sn 192.168.20.0/24 2>/dev/null | grep -B1 -i wyze
```

Default SSH: `root@<camera-ip>`, password `12345`.

---

### Path B — Sysupgrade from Thingino

Use this for: **cameras already running Thingino firmware**.

Thingino is used purely as a vector to flash the image. No WiFi credentials are migrated —
Thingino stores WiFi in `/etc/wpa_supplicant.conf`, not in U-Boot env, so the old rootfs
contents are lost when we overwrite it. You must provide WiFi credentials at build time
or set them manually after the upgrade.

> **⚠️ TENTATIVE — pending full end-to-end testing.**

#### Step 1 — Build with credentials

```bash
./build_wyze_image.sh --ssid "Your Network" --password "your-password"
```

This produces `wyze-v3-openipc-fullflash.bin` (16MB).

#### Step 2 — Upload the fullflash image to the camera

The camera has no sftp-server, so use an SSH pipe:

```bash
cat wyze-v3-openipc-fullflash.bin | ssh root@<thingino-camera-ip> "cat > /tmp/openipc-fullflash.bin"
```

#### Step 3 — Flash via sysupgrade

```bash
ssh root@<thingino-camera-ip>
# On the camera:
sysupgrade /tmp/openipc-fullflash.bin
```

Thingino's `sysupgrade` will validate the image, write to the upgrade partition (mtd6),
then flash each partition to its correct offset and reboot.

#### Step 4 — Verify

After ~60 seconds, the camera should be on WiFi:

```bash
ssh root@<camera-ip> "pidof majestic && echo OK"
curl -u root:12345 http://<camera-ip>/image.jpg -o test.jpg
```
---

## Post-Install

### WiFi credentials

In case you didn't bake it into the image you built, set or change WiFi credentials via U-Boot env:

```bash
fw_setenv wlandev rtl8189ftv-t31-wyze-v3
fw_setenv wlanssid "Your Network SSID"
fw_setenv wlanpass "your-wifi-password"
reboot
```

### How WiFi works

The RTL8189FTV is on the SDIO bus. The T31X kernel has `jzmmc` built in (not a module),
so SDIO is scanned at kernel init before any GPIOs are set — the WiFi chip won't be
detected unless SDIO is re-triggered after GPIO setup.

OpenIPC handles this via `/etc/wireless/sdio` when `wlandev` is set to
`rtl8189ftv-t31-wyze-v3`. That entry:

1. Sets GPIO 57 HIGH (powers the WiFi chip)
2. Writes `"INSERT"` to `/sys/devices/platform/jzmmc_v1.2.1/present` (triggers SDIO rescan)
3. Runs `modprobe 8189fs rtw_power_mgnt=0 rtw_enusbss=0`

Then wpa_supplicant starts with credentials pulled from U-Boot env via `fw_printenv`.

### WPA3 transition mode

The 8189fs driver supports WPA2-PSK only. If your AP advertises SAE+PSK (WPA3 transition
mode), the camera will still connect using WPA2-PSK. You may see `FT: Invalid key management
type` warnings in wpa_supplicant — these are harmless.

### Streaming

- RTSP: `rtsp://root:12345@<camera-ip>/stream=0`
- JPEG snapshot: `http://root:12345@<camera-ip>/image.jpg`
- Metrics: `http://root:12345@<camera-ip>/metrics`

### USB Ethernet

Plug in a USB-C to Ethernet adapter (RTL8152 or compatible CDC Ethernet device). The
`cdc_ether` and `usbnet` modules are pre-loaded. eth0 will get DHCP automatically.

### SSH key authentication

```bash
ssh root@<camera-ip> "mkdir -p /root/.ssh && chmod 700 /root/.ssh"
cat ~/.ssh/id_ed25519.pub | ssh root@<camera-ip> "cat >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"
```

### Hostname

```bash
echo 'wyze-cam-v3-1' > /etc/hostname
hostname wyze-cam-v3-1
```

---

## Known limitations

- **UART BootROM injection:** The T31X has **no UART bootROM injection protocol**. If you
  brick the camera, the only recovery path is CH341A direct flash write. Keep your flash backups.
- **No sftp-server:** `scp` does not work. Use `cat file | ssh "cat > /remote/path"` for file transfers.
- **Rootfs size:** The image is ~7.8MB of the 8MB rootfs partition. There is ~200KB of headroom.
  Adding large binaries may exceed the partition limit.
- **hostapd dependency:** The rescue AP and AP bridge mode require `hostapd`, which must be
  extracted from a live camera (`ssh root@camera "cat /usr/bin/hostapd" > hostapd.bin`) and
  placed in the repo root before building.
