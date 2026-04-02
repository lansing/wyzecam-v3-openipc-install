#!/usr/bin/env python3
"""
fix_wifi_mode.py — U-Boot intercept recovery.

The camera hangs indefinitely at boot because S45wifi_mode calls
`udhcpc -i br0 -q` with no DHCP server reachable — it never exits.

Fix sequence:
  1. Power-cycle and intercept U-Boot autoboot.
  2. Override bootargs to init=/bin/sh (raw shell, no init scripts).
  3. After "Starting kernel ..." fires (U-Boot decompression complete),
     wait for Linux to mount rootfs and sh to start, then probe with
     a unique echo to confirm shell is ready.
  4. Mount JFFS2 overlay, write MODE=client to wifi_mode.conf,
     deploy updated S45wifi_mode.
  5. Reboot — clean boot, MODE=client, S45wifi_mode exits in <1 s.
  6. SSH to camera on WiFi.
"""

import os, sys, time, base64, hashlib, re, serial, requests

UART       = '/dev/tty.usbserial-BG01OQ8C'
BAUD       = 115200
HA_URL     = 'http://garzas.lan:8123/api'
HA_PLUG    = 'switch.path_lights'
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
S45_LOCAL  = os.path.join(SCRIPT_DIR, 'S45wifi_mode')
UBOOT_PROMPT  = 'OpenIPC # '
AUTOBOOT_MSG  = 'Press ENTER to interrupt boot'
SYNC_TAG      = 'SHELLSYNC_8675309'

CONF_CLIENT = (
    'MODE=client\n'
    'AP_SSID=MyAP\n'
    'AP_CHANNEL=6\n'
    'AP_HW_MODE=g\n'
    'AP_PASSPHRASE=\n'
    'AP_BRIDGE_IFACE=eth0\n'
    'AP_FALLBACK_TO_CLIENT=yes\n'
)

# ── HA ──────────────────────────────────────────────────────────────────────
def ha_token():
    for p in [os.path.join(SCRIPT_DIR,'..','burn','HA_API_TOKEN'),
              os.path.join(SCRIPT_DIR,'HA_API_TOKEN')]:
        p = os.path.normpath(p)
        if os.path.exists(p): return open(p).read().strip()
    raise FileNotFoundError('HA_API_TOKEN not found')

def ha_switch(state):
    r = requests.post(
        f'{HA_URL}/services/switch/{"turn_on" if state else "turn_off"}',
        headers={'Authorization':f'Bearer {ha_token()}','Content-Type':'application/json'},
        json={'entity_id':HA_PLUG}, timeout=5)
    r.raise_for_status()
    print(f'[HA] plug {"ON" if state else "OFF"}', flush=True)

# ── UART ────────────────────────────────────────────────────────────────────
def read_until(ser, markers, timeout=60, echo=True):
    buf, deadline = b'', time.time() + timeout
    while time.time() < deadline:
        chunk = ser.read(ser.in_waiting or 1)
        if chunk:
            buf += chunk
            if echo:
                sys.stdout.buffer.write(chunk); sys.stdout.buffer.flush()
            text = buf.decode('utf-8', errors='replace')
            for m in markers:
                if m in text:
                    time.sleep(0.05)
                    extra = ser.read(ser.in_waiting)
                    if extra:
                        buf += extra
                        if echo:
                            sys.stdout.buffer.write(extra); sys.stdout.buffer.flush()
                    return buf.decode('utf-8', errors='replace'), m
        else:
            time.sleep(0.02)
    return buf.decode('utf-8', errors='replace'), None

def drain(ser, secs=0.5):
    deadline = time.time() + secs
    while time.time() < deadline:
        ser.read(ser.in_waiting or 1); time.sleep(0.02)
    ser.reset_input_buffer()

def send(ser, data):
    ser.write(data if isinstance(data,bytes) else data.encode()); ser.flush()

def cmd(ser, command, timeout=20):
    send(ser, command+'\n')
    out, _ = read_until(ser, [SYNC_TAG], timeout=timeout, echo=True)
    return out

def sync_shell(ser, retries=5):
    print('[*] Syncing shell ...', flush=True)
    for _ in range(retries):
        drain(ser, 0.3)
        send(ser, f"export PS1='{SYNC_TAG} '\n")
        out, m = read_until(ser, [SYNC_TAG], timeout=8, echo=True)
        if m:
            drain(ser, 0.1); print('[*] Shell synced.', flush=True); return True
        send(ser, '\n'); time.sleep(0.5)
    return False

# ── file transfer ────────────────────────────────────────────────────────────
CHUNK = 512

def transfer_file(ser, local_path, remote_path):
    data = open(local_path,'rb').read()
    md5  = hashlib.md5(data).hexdigest()
    print(f'  {os.path.basename(local_path)} → {remote_path}  ({len(data)} B  md5={md5})', flush=True)
    if 'XFERSTART' not in cmd(ser, f'rm -f {remote_path} && touch {remote_path} && echo XFERSTART', timeout=8):
        print('  [!] pre-clear failed'); return False
    chunks = [data[i:i+CHUNK] for i in range(0,len(data),CHUNK)]
    for i, chunk in enumerate(chunks):
        b64 = base64.b64encode(chunk).decode('ascii')
        tag = f'OK{i}'
        out = cmd(ser, f'printf "%s" "{b64}" | base64 -d >> {remote_path} && echo {tag}', timeout=15)
        if tag not in out:
            print(f'\n  [!] chunk {i} tag missing: {out[-200:]}'); return False
        if (i+1)%20==0 or i==len(chunks)-1:
            print(f'  chunk {i+1}/{len(chunks)} ({(i+1)/len(chunks)*100:.0f}%)', flush=True)
    result = cmd(ser, f'md5sum {remote_path}', timeout=10)
    if md5 in result:
        print('  MD5 OK', flush=True); return True
    print(f'  [!] MD5 mismatch: {result[-200:]}'); return False

# ── main ────────────────────────────────────────────────────────────────────
def main():
    ser = serial.Serial(UART, BAUD, timeout=0.1)

    # ── 1. Power cycle ────────────────────────────────────────────────────
    print('[*] Power cycling ...', flush=True)
    ha_switch(False); time.sleep(4); ha_switch(True)

    # ── 2. Catch U-Boot autoboot message ─────────────────────────────────
    print(f'[*] Watching for "{AUTOBOOT_MSG}" ...', flush=True)
    out, m = read_until(ser, [AUTOBOOT_MSG, UBOOT_PROMPT], timeout=20)
    if not m:
        print('[!] Missed U-Boot window'); ser.close(); sys.exit(1)

    print('\n[*] Sending ENTER to stop autoboot ...', flush=True)
    send(ser, '\r\n')
    # Give it a couple of tries to get the U-Boot prompt
    out2, m2 = read_until(ser, [UBOOT_PROMPT], timeout=3, echo=True)
    if not m2:
        for _ in range(3):
            send(ser, '\r\n')
            out3, m3 = read_until(ser, [UBOOT_PROMPT], timeout=2, echo=True)
            if m3: break
        else:
            print('[!] Could not get U-Boot prompt'); ser.close(); sys.exit(1)

    # ── 3. Set init=/bin/sh and boot ─────────────────────────────────────
    print('\n[*] At U-Boot — setting init=/bin/sh ...', flush=True)
    drain(ser, 0.3)

    send(ser, 'printenv bootargs\n')
    env_out, _ = read_until(ser, [UBOOT_PROMPT], timeout=5, echo=True)
    match = re.search(r'bootargs=(.+)', env_out)
    if match:
        orig_args = match.group(1).strip()
        new_args = re.sub(r'init=\S+', 'init=/bin/sh', orig_args)
    else:
        new_args = ('console=ttyS1,115200 panic=10 root=/dev/mtdblock3 '
                    'init=/bin/sh mtdparts=jz_sfc:256k(boot),64k(env),'
                    '2048k(kernel),8192k(rootfs),-(rootfs_data) '
                    'mem=64M rmem=64M@0x4000000 nogmac')
    print(f'[*] bootargs: {new_args}', flush=True)

    send(ser, f'setenv bootargs "{new_args}"\n')
    read_until(ser, [UBOOT_PROMPT], timeout=3, echo=True)
    print('[*] Booting ...', flush=True)
    send(ser, 'boot\n')

    # ── 4. Wait for "Starting kernel ..." BEFORE sending anything ─────────
    # This message appears after U-Boot decompresses the kernel and jumps to
    # the entry point — safely past the decompression `####` progress that
    # would otherwise match `# ` and trick us into sending commands too early.
    print('[*] Waiting for "Starting kernel ..." (do NOT send anything yet) ...', flush=True)
    out, m = read_until(ser, ['Starting kernel'], timeout=20)
    if not m:
        print('[!] "Starting kernel" not seen'); ser.close(); sys.exit(1)
    print('\n[*] Kernel started — waiting 12 s for rootfs mount + sh start ...', flush=True)
    time.sleep(12)

    # ── 5. Probe with unique echo to confirm shell is ready ────────────────
    # With init=/bin/sh and console=ttyS1, /bin/sh has stdin/stdout on the
    # UART.  We send a unique echo and wait for it to come back.
    print('[*] Probing for shell ...', flush=True)
    PROBE = 'PROBE_8675309'
    for attempt in range(5):
        drain(ser, 0.3)
        send(ser, f'echo {PROBE}\n')
        out, m = read_until(ser, [PROBE], timeout=5, echo=True)
        if m:
            print(f'\n[*] Shell confirmed (attempt {attempt+1}).', flush=True)
            break
        time.sleep(1)
    else:
        print('[!] No shell response after 5 attempts'); ser.close(); sys.exit(1)

    # ── 6. Sync shell ─────────────────────────────────────────────────────
    if not sync_shell(ser):
        print('[!] Shell sync failed'); ser.close(); sys.exit(1)

    # ── 7. Mount filesystems and JFFS2 overlay ────────────────────────────
    print('\n[*] Mounting filesystems ...', flush=True)
    for c in [
        'mount -t proc proc /proc 2>/dev/null || true',
        'mount -t sysfs sysfs /sys 2>/dev/null || true',
        'mkdir -p /mnt',
        'mount -t jffs2 /dev/mtdblock4 /mnt && echo JFFS_OK',
    ]:
        result = cmd(ser, c, timeout=10)
        if c.endswith('JFFS_OK') and 'JFFS_OK' not in result:
            print(f'  [!] JFFS2 mount may have failed: {result[-200:]}')
            # continue anyway — maybe it worked silently

    # ── 8. Locate and write wifi_mode.conf ────────────────────────────────
    print('\n[*] Locating overlay structure ...', flush=True)
    result = cmd(ser, 'ls /mnt/', timeout=5)
    print(f'  /mnt/ contents: {result[-200:]}', flush=True)

    # Try to find an existing wifi_mode.conf first
    result = cmd(ser, 'find /mnt -name wifi_mode.conf 2>/dev/null', timeout=10)
    existing = [l.strip() for l in result.splitlines() if 'wifi_mode.conf' in l and l.startswith('/')]
    print(f'  Existing wifi_mode.conf in overlay: {existing}', flush=True)

    # Determine target path based on what we find in /mnt/
    mnt_ls = cmd(ser, 'ls /mnt/', timeout=5)
    if 'upper' in mnt_ls:
        conf_target = '/mnt/upper/etc/wifi_mode.conf'
        s45_target  = '/mnt/upper/etc/init.d/S45wifi_mode'
    else:
        conf_target = '/mnt/etc/wifi_mode.conf'
        s45_target  = '/mnt/etc/init.d/S45wifi_mode'

    if existing:
        conf_target = existing[0]
        s45_target  = os.path.join(os.path.dirname(os.path.dirname(conf_target)),
                                   'init.d', 'S45wifi_mode')

    print(f'  Writing wifi_mode.conf to {conf_target} ...', flush=True)
    cmd(ser, f'mkdir -p {os.path.dirname(conf_target)}', timeout=5)
    tag = 'CONFWRITEOK'
    result = cmd(ser,
        f"cat > {conf_target} << 'HEREDOC_END'\n{CONF_CLIENT}HEREDOC_END\necho {tag}",
        timeout=10)
    if tag in result:
        print('  wifi_mode.conf written.', flush=True)
    else:
        print(f'  [!] write may have failed: {result[-200:]}')

    cmd(ser, f'cat {conf_target}', timeout=5)

    # ── 9. Deploy updated S45wifi_mode ────────────────────────────────────
    print(f'\n[*] Deploying S45wifi_mode to {s45_target} ...', flush=True)
    cmd(ser, f'mkdir -p {os.path.dirname(s45_target)}', timeout=5)
    if not transfer_file(ser, S45_LOCAL, s45_target):
        print('[!] Transfer failed'); ser.close(); sys.exit(1)
    cmd(ser, f'chmod 755 {s45_target} && echo CHMOD_OK', timeout=5)

    # ── 10. Sync and reboot ───────────────────────────────────────────────
    print('\n[*] Syncing flash ...', flush=True)
    cmd(ser, 'sync', timeout=15)

    print('[*] Rebooting ...', flush=True)
    send(ser, 'reboot -f\n')

    # ── 11. Wait for clean boot + WiFi ────────────────────────────────────
    # With MODE=client, S45wifi_mode exits immediately — boot should be fast.
    print('[*] Waiting for login prompt (up to 60 s) ...', flush=True)
    out, m = read_until(ser, ['login:', 'Login:'], timeout=60)
    if not m:
        print('[!] No login prompt after reboot — it might still be booting.', flush=True)
        out, m = read_until(ser, ['login:', 'Login:'], timeout=60)
        if not m:
            print('[!] Still no login. Camera may need manual check.', flush=True)
            ser.close(); return

    print(f'\n[*] Login prompt!', flush=True)
    send(ser, 'root\n')
    out2, m2 = read_until(ser, ['Password:', '# '], timeout=10, echo=True)
    if m2 and 'assword' in m2:
        send(ser, '12345\n')
        read_until(ser, ['# '], timeout=10, echo=True)

    if not sync_shell(ser):
        print('[!] Post-reboot sync failed'); ser.close(); return

    # ── 12. Confirm mode and WiFi ─────────────────────────────────────────
    cmd(ser, 'cat /etc/wifi_mode.conf', timeout=5)

    print('[*] Waiting 25 s for WiFi association ...', flush=True)
    time.sleep(25)

    result = cmd(ser, 'ip addr show wlan0 | grep "inet "', timeout=10)
    match = re.search(r'inet (\d+\.\d+\.\d+\.\d+)', result)
    if match:
        ip = match.group(1)
        print(f'\n[OK] Camera on WiFi: {ip}', flush=True)
        print(f'[OK] ssh root@{ip}  (password: 12345)', flush=True)
    else:
        print('[!] wlan0 no IP yet:', flush=True)
        cmd(ser, 'iwconfig wlan0', timeout=5)
        cmd(ser, 'ip addr', timeout=5)

    ser.close()
    print('\nDone.', flush=True)

if __name__ == '__main__':
    main()
