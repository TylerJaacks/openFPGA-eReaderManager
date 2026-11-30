#!/usr/bin/env python3
"""
Package the core for the Pocket's SD card.

  python3 tools/package.py [ap_core.rbf] [--version 0.2.0] [--date 2026-12-01] [--out build]

The bitstream defaults to the first of build/quartus/output_files/ap_core.rbf
(scripts/build_bitstream.sh) and src/fpga/output_files/ap_core.rbf (compiled in the
Quartus GUI). It is bit-reversed into Cores/<core>/bitstream.rbf_r, as openFPGA expects.

Output, in --out (default build/):
  sdcard/                                       the SD-card tree, ready to copy
  eReaderManager.eReaderInjector_<version>_<date>.zip   the same tree, zipped

--version / --date override core.json's version and date_release in the package only;
the copy in dist/ is not modified. Release builds use them to stamp the tag's version.

Works with Python 3.5+ (the Quartus 18.1 Docker image ships Python 3.5).
"""
import argparse
import json
import os
import re
import shutil
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIST = os.path.join(ROOT, 'dist')
CORE_ID = 'eReaderManager.eReaderInjector'
CORE_REL = os.path.join('Cores', CORE_ID)
RBF_CANDIDATES = (
    os.path.join(ROOT, 'build', 'quartus', 'output_files', 'ap_core.rbf'),
    os.path.join(ROOT, 'src', 'fpga', 'output_files', 'ap_core.rbf'),
)
JSON_FILES = ('core.json', 'data.json', 'input.json', 'interact.json', 'video.json',
              'audio.json', 'variants.json')
REV = bytes(int('{:08b}'.format(i)[::-1], 2) for i in range(256))


def fail(msg):
    sys.exit('package.py: ' + msg)


def find_rbf(arg):
    if arg:
        if not os.path.isfile(arg):
            fail('bitstream not found: %s' % arg)
        return arg
    for path in RBF_CANDIDATES:
        if os.path.isfile(path):
            return path
    fail('no bitstream found (looked for %s). Build one first: make docker-build, or '
         'scripts/build_bitstream.sh with Quartus installed.'
         % ' and '.join(os.path.relpath(p, ROOT) for p in RBF_CANDIDATES))


def main():
    ap = argparse.ArgumentParser(description='Package the core for the SD card.')
    ap.add_argument('rbf', nargs='?', help='Quartus .rbf (default: newest build output)')
    ap.add_argument('--version', help='override core.json version (e.g. 0.2.0)')
    ap.add_argument('--date', help='override core.json date_release (YYYY-MM-DD)')
    ap.add_argument('--out', default=os.path.join(ROOT, 'build'), help='output directory')
    args = ap.parse_args()

    if args.version and not re.match(r'^\d+\.\d+\.\d+([.-][0-9A-Za-z.-]+)?$', args.version):
        fail('--version must look like 1.2.3 (got %r)' % args.version)
    if args.date and not re.match(r'^\d{4}-\d{2}-\d{2}$', args.date):
        fail('--date must be YYYY-MM-DD (got %r)' % args.date)

    rbf = find_rbf(args.rbf)
    with open(rbf, 'rb') as f:
        bitstream = f.read()
    if len(bitstream) < 100000:
        fail('%s is only %d bytes; is it really a Cyclone V .rbf?' % (rbf, len(bitstream)))

    # Validate the core definition before packaging it.
    core_dir = os.path.join(DIST, CORE_REL)
    for name in JSON_FILES:
        with open(os.path.join(core_dir, name)) as f:
            try:
                json.load(f)
            except ValueError as e:
                fail('%s is not valid JSON: %s' % (os.path.join(CORE_REL, name), e))
    for rel in (os.path.join(CORE_REL, 'icon.bin'), os.path.join('Platforms', '_images', 'ereader.bin')):
        if not os.path.isfile(os.path.join(DIST, rel)):
            fail('missing dist/%s (run tools/make_assets.py)' % rel)

    with open(os.path.join(core_dir, 'core.json')) as f:
        core = json.load(f)
    meta = core['core']['metadata']
    if args.version:
        meta['version'] = args.version
    if args.date:
        meta['date_release'] = args.date
    if core['core']['cores'][0]['filename'] != 'bitstream.rbf_r':
        fail('core.json cores[0].filename must be bitstream.rbf_r')

    # Stage the SD-card tree: dist/ + bitstream + (possibly stamped) core.json.
    stage = os.path.join(args.out, 'sdcard')
    if os.path.isdir(stage):
        shutil.rmtree(stage)
    shutil.copytree(DIST, stage, ignore=shutil.ignore_patterns('.*'))
    with open(os.path.join(stage, CORE_REL, 'bitstream.rbf_r'), 'wb') as f:
        f.write(bitstream.translate(REV))
    with open(os.path.join(stage, CORE_REL, 'core.json'), 'w') as f:
        json.dump(core, f, indent=4)
        f.write('\n')

    zpath = os.path.join(args.out, '%s_%s_%s.zip' % (CORE_ID, meta['version'], meta['date_release']))
    with zipfile.ZipFile(zpath, 'w', zipfile.ZIP_DEFLATED) as z:
        for base, dirs, files in os.walk(stage):
            dirs.sort()
            for name in sorted(files):
                full = os.path.join(base, name)
                z.write(full, os.path.relpath(full, stage))

    print('bitstream: %s (%d bytes)' % (os.path.relpath(rbf, ROOT), len(bitstream)))
    print('version:   %s (%s)' % (meta['version'], meta['date_release']))
    print('sd card:   %s' % os.path.relpath(stage, ROOT))
    print('zip:       %s' % os.path.relpath(zpath, ROOT))


if __name__ == '__main__':
    main()
