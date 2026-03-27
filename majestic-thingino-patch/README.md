# majestic-thingino-patch

Runs the OpenIPC `majestic` streamer on a **Wyze Cam V3** that has **Thingino** firmware
installed, without modifying permanent storage.

## Background

Thingino ships `prudynt` as its streamer. On some cameras over WiFi, prudynt produces
artifacts and stream instability. OpenIPC's `majestic` is an alternative streamer that
targets the same Ingenic T31X SoC.

The catch: majestic is built for an OpenIPC environment and needs several adjustments to
run under Thingino's kernel. This script automates all of them.

## Tested configuration

| Component | Version |
|-----------|---------|
| Camera | Wyze Cam V3 |
| SoC | Ingenic T31X |
| Sensor | GC2053 |
| Firmware | Thingino `stable+3bf4f43` (2026-02-23) |
| OpenIPC firmware | `openipc.t31-nor-lite.tgz` from OpenIPC/firmware `latest` |
| Majestic version | `master+97cfa95`, built 2026-03-23 |

## Prerequisites

**macOS host:**
```bash
brew install squashfs   # provides unsquashfs
# python3 and ssh are assumed to be present
```

**Camera:**
- Thingino firmware running
- SSH access with pre-shared key (no password prompt)
- ~15MB free in `/tmp` (tmpfs, 46MB total)

## Quick start

```bash
cd majestic-thingino-patch

# Deploy majestic to /tmp (lost on reboot):
./deploy-majestic.sh

# Override camera address:
./deploy-majestic.sh --camera root@192.168.1.42

# Skip re-downloading if you already have the firmware in cache/:
./deploy-majestic.sh --no-download
```

Once running, connect with:
```bash
# RTSP — must use TCP transport; UDP RTP is dropped on WiFi
ffplay -rtsp_transport tcp "rtsp://root:<password>@wyzecam-v3-5.lan:554/ch0"

# HTTP snapshot (auth = Linux root password)
curl "http://root:<password>@wyzecam-v3-5.lan:8081/image.jpg" > snap.jpg

# Metrics (no auth)
curl http://wyzecam-v3-5.lan:8081/metrics
```

## What the script does

### 1. Download firmware
Downloads `openipc.t31-nor-lite.tgz` from the OpenIPC/firmware `latest` release.
Cached in `./cache/` — skip with `--no-download`.

### 2. Extract rootfs
Extracts `rootfs.squashfs.t31` using `unsquashfs`.

### 3. Patch majestic binary (4 patches, all same-length byte substitutions)

| Patch | What | Why |
|-------|------|-----|
| `/etc/majestic.yaml` → `/tmp/majestic.yaml` | Config file path | Thingino's overlay partition is full; can't write to `/etc` |
| `/etc/sensors/` → `/tmp/sensors/` | Sensor config dir | Same reason |
| `/etc/sensor/` → `/tmp/sensor/` | Sensor config dir (fallback) | Same reason |
| `%s_%s\0` → `%s\0\0\0\0` | Sensor name format string | Majestic constructs `gc2053_i2c` from `gc2053` + `_i2c`, but Thingino's `sensor_gc2053_t31.ko` registers the subdev as plain `gc2053`. `IMP_ISP_AddSensor("gc2053_i2c")` fails with "Failed to acquire subdev". Removing the `_%s` makes it pass `gc2053` instead. |

Patches are applied by `patch_majestic.py` using pattern search — not hardcoded offsets —
so they work across minor firmware updates (with a warning if the MD5 changes).

### 4. Collect libraries
Copies OpenIPC versions of libraries that Thingino either doesn't have or ships at
incompatible versions:

| Library | Reason |
|---------|--------|
| `libjson-c.so.5` | Not on Thingino |
| `libz.so.1` | Not in Thingino's library path |
| `libogg.so.0` | Not on Thingino |
| `libmbedtls.so.13` | Thingino has v3.x (`.so.21`); majestic needs v2.x (`.so.13`) |
| `libmbedcrypto.so.6` | Same version mismatch |
| `libmbedx509.so.1` | Same version mismatch |
| `libevent_*-2.2.so.1` | Not on Thingino |

**Not bundled:** `libimp.so`, `libalog.so`, `libsysutils.so` — the system Thingino versions
are used because they match the camera's ISP kernel modules. The OpenIPC versions produce
`IMP_ISP_AddSensor failed` even with the sensor name fix.

### 5. Transfer and start
Transfers everything via SSH pipe (Thingino has no `sftp-server`), then:
- Kills `prudynt` with SIGTERM and waits 2 seconds for it to call `IMP_ISP_Close()`
- Starts majestic with `LD_LIBRARY_PATH=/tmp/majestic-libs:/lib:/usr/lib`

**Do not rmmod/insmod `tx-isp-t31`**: doing so puts the module into a permanent
"Unloading" state from which recovery requires a reboot. The kernel modules from
Thingino's boot are already in a valid state — majestic can open the ISP directly
once prudynt has released it.

## Editing the config

**Temporary mode** (`--mode tmp`, default): The config is generated fresh from a
hardcoded template in `deploy-majestic.sh` on every run. To make a permanent change,
edit the `majestic.yaml` heredoc in the script, then redeploy.

**Permanent mode** (`--mode permanent`): The config lives at
`/opt/majestic-install/majestic.yaml` on the camera. Edit it directly:

```bash
ssh root@wyzecam-v3-5.lan "vi /opt/majestic-install/majestic.yaml"
# then restart majestic to pick up the change:
ssh root@wyzecam-v3-5.lan "/etc/init.d/S95majestic restart"
```

Changes survive reboots because `/opt` is a persistent JFFS2 partition.

## RTSP transport note

UDP RTP packets are dropped between the camera's WiFi interface and the Mac in most
home router configurations. Always use `-rtsp_transport tcp` in ffplay/ffprobe. Most
NVR software (Frigate, Blue Iris, etc.) uses TCP by default or has a setting for it.

## Restoring prudynt

```bash
ssh root@wyzecam-v3-5.lan "kill \$(pidof majestic); prudynt &"
```

Majestic lives entirely in `/tmp` and does not survive a reboot — the camera reboots
cleanly into stock Thingino/prudynt.

## Permanent installation

```bash
./deploy-majestic.sh --mode permanent
```

Installs to `/opt/majestic-install/` (8MB JFFS2 partition, ~7.7MB free) and writes
`/etc/init.d/S95majestic` to the 224KB overlay partition (59% used, ~92KB free).

On every boot, S95majestic:
1. Kills prudynt (SIGTERM, waits 2s for `IMP_ISP_Close()`)
2. Copies config/sensor files from `/opt/` to `/tmp/` (majestic binary is patched to look there)
3. Starts majestic from `/opt/majestic-install/majestic`

To restore prudynt:
```bash
ssh root@wyzecam-v3-5.lan "rm /etc/init.d/S95majestic && reboot"
```

## Firmware version

The OpenIPC `latest` release is a rolling tag — there is no immutable pinned URL.
The script verifies the downloaded majestic MD5 against the known-good value and warns
(but does not fail) if it differs, since patches are pattern-based and should survive
minor binary changes.

Known-good majestic MD5: `d1cf8a3a450537f6df2e386c63c5fda2` (master+97cfa95, built 2026-03-23)
Firmware source: `https://github.com/OpenIPC/firmware/releases/download/latest/openipc.t31-nor-lite.tgz`
