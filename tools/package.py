#!/usr/bin/env python3
"""
Package the core for the Pocket's SD card.

  python3 tools/package.py [path/to/ap_core.rbf]

Default bitstream: src/fpga/output_files/ap_core.rbf (Quartus output). Produces
dist/Cores/eReaderManager.eReaderInjector/bitstream.rbf_r and
build/eReaderManager.eReaderInjector_<version>_<date>.zip containing dist/'s tree
(Cores/, Platforms/, Assets/), ready to extract onto the SD card root.
"""
import json
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE_ID = 'eReaderManager.eReaderInjector'
CORE_DIR = os.path.join(ROOT, 'dist', 'Cores', CORE_ID)
REV = bytes(int('{:08b}'.format(i)[::-1], 2) for i in range(256))


def main():
    rbf = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, 'src', 'fpga', 'output_files', 'ap_core.rbf')
    if not os.path.exists(rbf):
        sys.exit('bitstream not found: %s (compile src/fpga/ap_core.qpf in Quartus first)' % rbf)
    with open(rbf, 'rb') as f:
        data = f.read()
    with open(os.path.join(CORE_DIR, 'bitstream.rbf_r'), 'wb') as f:
        f.write(data.translate(REV))

    for name in ('core.json', 'data.json', 'input.json', 'interact.json', 'video.json',
                 'audio.json', 'variants.json'):
        with open(os.path.join(CORE_DIR, name)) as f:
            json.load(f)
    for path in (os.path.join(CORE_DIR, 'icon.bin'),
                 os.path.join(ROOT, 'dist', 'Platforms', '_images', 'ereader.bin')):
        if not os.path.exists(path):
            sys.exit('missing %s (run tools/make_assets.py)' % path)

    with open(os.path.join(CORE_DIR, 'core.json')) as f:
        meta = json.load(f)['core']['metadata']
    os.makedirs(os.path.join(ROOT, 'build'), exist_ok=True)
    zpath = os.path.join(ROOT, 'build', '%s_%s_%s.zip' % (CORE_ID, meta['version'], meta['date_release']))
    dist = os.path.join(ROOT, 'dist')
    with zipfile.ZipFile(zpath, 'w', zipfile.ZIP_DEFLATED) as z:
        for base, dirs, files in os.walk(dist):
            dirs.sort()
            for name in sorted(files):
                if name.startswith('.'):
                    continue
                full = os.path.join(base, name)
                z.write(full, os.path.relpath(full, dist))
    print('bitstream %d bytes -> %s' % (len(data), zpath))


if __name__ == '__main__':
    main()
