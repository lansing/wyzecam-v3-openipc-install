# Wyze Cam V3 OpenIPC Builder

Builds a pre-patched OpenIPC image for the Wyze Cam V3 (T31X + RTL8189FTV WiFi variant).

## What this is

OpenIPC is an open-source firmware for IP cameras. This project builds a customized rootfs for the Wyze Cam V3 that:

- Patches the sensor name so majestic can find the correct ISP firmware file
- Installs a working hostapd binary for AP mode
- Configures IRCut, IR LED daemon, and other Wyze-specific bits
- Sets up U-Boot environment variables for the T31X SoC
- Fixes the network init script to avoid bringing up eth0 if no link exists (avoids some routing issues)

## Why OpenIPC instead of Thingino?

Thingino is easier to install and has a friendlier first-run experience. But its streamer (prudynt) produces corrupted frames under WiFi load on this hardware. OpenIPC's majestic streamer is more stable, produces clean uncorrupted video over WiFi, and has lower CPU overhead.

The tradeoff: the installation method below requires a flash programmer (CH341A + SOIC-8 clip) and assumes some comfort with hardware-level flashing. **USB Ethernet adapter is recommended** as a recovery path in case WiFi fails on first boot. This OTG 3-way splitter works well: https://www.amazon.com/dp/B07FY9Z9GD. You can use most RTL USB ethernet adapters with the drivers included in the image.

UART connection to the camera is also recommended for first-time installs in case something goes wrong. No guarantees!

## Build the image

Requires: `bash`, `python3`, `unsquashfs`, `mksquashfs`, `curl`, `sshpass`

```bash
./build_wyze_image.sh --ssid "YOUR_WIFI_SSID" --password "YOUR_WIFI_PASSWORD"
```

Output:
- `wyze-v3-openipc-fullflash.bin` — full 16MB flash image for initial install via programmer
- `wyze-v3-openipc-rootfs.bin` — rootfs only, for OTA sysupgrade
- `wyze-v3-openipc-kernel.bin` — kernel only, rarely needed

## What the build script changes

- Patches majestic sensor name lookup (`gc2053_i2c` → `gc2053`) so the ISP firmware loads correctly
- Installs a pre-extracted hostapd binary (stock OpenIPC build lacks the WiFi chip firmware needed to run it)
- Writes `/etc/majestic.yaml` with sensible defaults (1080p H.264, IRCut pins configured, web UI on port 80)
- Installs ir-led-daemon.sh and S95majestic init script for automatic IR cut and night mode
- Installs rescue-ap.sh and S45rescue for a fallback AP if the camera cannot obtain a network address
- Patches `/etc/init.d/S40network` to skip Ethernet (`eth0`) when the cable is unplugged — avoids DHCP fallback to 192.168.1.10 which can conflict with user's networks
- Writes WiFi credentials into S01firstboot so the camera joins your network on first boot
- Sets U-Boot environment variables (`soc=t31`, `wlandev=rtl8189ftv-t31-wyze-v3`, memory split, etc.)
- Enables USB Ethernet CDC driver in `/etc/modules`

## Flash the camera

**Detect the chip first to verify the clip is seated properly:**

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -r /tmp/flash_read.bin
```

If flashrom reports the chip ID correctly, the connection is good. If it reports all 0xFF or shows no chip, reseat the clip.

**Write the fullflash image:**

```bash
flashrom -p ch341a_spi -c "GD25Q128C" -w wyze-v3-openipc-fullflash.bin
```

How to use a flash programmer is out of scope for this document. The CH341A is a common SPI flash programmer; there are many tutorials online.

## First boot

On first boot the camera will:

1. Read WiFi credentials from U-Boot environment and attempt to join your network
2. If Ethernet USB adapter is connected, bring it up via DHCP
3. If neither WiFi nor Ethernet gets an IP within 80 seconds, start a rescue AP on wlan0

Watch your router's DHCP lease table, or connect to the rescue AP SSID (e.g. `wyze-rescue-4c24ce`). Then open `http://172.19.0.1` (replace with the actual IP assigned to the camera) in a browser.

Default root password in OpenIPC is `12345`.

## OTA upgrades

Once the camera is running OpenIPC, you can push updated images over the network without opening the camera.

**Prerequisites:** The camera must have `soc=t31` in its U-Boot environment. This *should* have been handled when we wrote the image to the flash chip, however it may have been erased or overridden.  In any case, it's safe to run this once:

```bash
ssh root@<camera-ip> 'fw_setenv soc t31'
```

**Build the updated image**, then push and flash:

```bash
# Transfer rootfs to camera (base64 pipe because OpenIPC lacks sftp/scp)
cat wyze-v3-openipc-rootfs.bin | base64 | sshpass -p '12345' ssh root@<camera-ip> \
  'cat > /tmp/rootfs.bin.b64 && base64 -d /tmp/rootfs.bin.b64 > /tmp/rootfs.bin && rm /tmp/rootfs.bin.b64'

# Flash
sshpass -p '12345' ssh root@<camera-ip> 'sysupgrade --rootfs=/tmp/rootfs.bin'
```

The camera will reboot automatically. Use the WiFi network to reconnect — do not disconnect power during the flash.

Always use this project's build script to produce images for OTA upgrades. Stock OpenIPC builds are not tested with this workflow.
