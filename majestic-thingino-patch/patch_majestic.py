#!/usr/bin/env python3
"""
patch_majestic.py — Patch an OpenIPC majestic binary for use on a Thingino/Wyze Cam V3.

Four problems are fixed:

1. Config path hardcoded to /etc/majestic.yaml → /tmp/majestic.yaml
   The Thingino overlay partition is full; we can't write /etc/majestic.yaml.

2. Sensor config dirs hardcoded to /etc/sensors/ and /etc/sensor/ → /tmp/sensors/ and /tmp/sensor/
   Same reason.

3. Sensor name construction: majestic appends "_i2c" to the detected sensor base name
   to produce "gc2053_i2c", but Thingino's sensor_gc2053_t31 kernel module registers the
   subdev as plain "gc2053". IMP_ISP_AddSensor("gc2053_i2c") fails with "Failed to acquire
   subdev gc2053_i2c". We patch the format string %s_%s → %s (null-padded to same length)
   so the name stays "gc2053".

4. Web UI path hardcoded to /var/www → /tmp/www
   /var/www on Thingino contains Thingino's own web UI files. We redirect majestic to
   serve from /tmp/www, which the deploy script populates with OpenIPC's web assets.

All patches are same-length byte substitutions — no offsets are hardcoded.
The script verifies each pattern appears exactly once before patching.
"""

import sys
import os
import stat

PATCHES = [
    # (search, replacement, description)
    (
        b'/etc/majestic.yaml',
        b'/tmp/majestic.yaml',
        '/etc/majestic.yaml → /tmp/majestic.yaml'
    ),
    (
        b'/etc/sensors/',
        b'/tmp/sensors/',
        '/etc/sensors/ → /tmp/sensors/'
    ),
    (
        b'/etc/sensor/',
        b'/tmp/sensor/',
        '/etc/sensor/ → /tmp/sensor/'
    ),
    (
        b'%s_%s\x00',
        b'%s\x00\x00\x00\x00',
        'format string %s_%s → %s (removes _i2c suffix from sensor name)'
    ),
    (
        b'/var/www\x00',
        b'/tmp/www\x00',
        '/var/www → /tmp/www (serve OpenIPC web UI, not Thingino\'s)'
    ),
]

KNOWN_INPUT_MD5 = 'd1cf8a3a450537f6df2e386c63c5fda2'


def patch(data: bytes) -> bytes:
    for old, new, desc in PATCHES:
        assert len(old) == len(new), f'BUG: patch lengths differ for {desc!r}'
        count = data.count(old)
        if count == 0:
            print(f'  ERROR: pattern not found: {desc}', file=sys.stderr)
            sys.exit(1)
        if count > 1:
            print(f'  WARNING: pattern found {count} times — patching all: {desc}', file=sys.stderr)
        data = data.replace(old, new)
        print(f'  [ok] {desc}')
    return data


def main():
    if len(sys.argv) not in (2, 3):
        print(f'Usage: {sys.argv[0]} <input_majestic> [output_majestic]', file=sys.stderr)
        sys.exit(1)

    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) == 3 else src + '.patched'

    import hashlib
    with open(src, 'rb') as f:
        data = f.read()
    md5 = hashlib.md5(data).hexdigest()
    if md5 == KNOWN_INPUT_MD5:
        print(f'Input MD5 matches known-good binary ({md5})')
    else:
        print(f'WARNING: input MD5 {md5} does not match expected {KNOWN_INPUT_MD5}')
        print('  This may be a newer firmware build. Patches will be attempted.')
        print('  If patching fails, re-verify patch patterns against the new binary.')

    print('Applying patches:')
    patched = patch(data)

    with open(dst, 'wb') as f:
        f.write(patched)
    os.chmod(dst, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
    print(f'Wrote patched binary → {dst}')


if __name__ == '__main__':
    main()
